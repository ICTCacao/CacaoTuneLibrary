// 「ファイル名を整える」の中身（Mac 版 RenameModel.swift / RenameHistory.swift と同じ考え方）。
// 画面にも Tauri にも触らない。ファイルの読み書きは Deps で受け取る。
import { repair } from "./cartext.ts";
import { type CleanRule, type CommonPhrase, applies, applyRules, compile, defaultRules, escapeRegex, escapeTemplate, findPhrases, newRule } from "./cleaner.ts";

export interface LibFile { path: string; channel: string; name: string; ext: string }
export interface MoveResult { from: string; ok: boolean; error: string | null }
export type StoreName = "rename-rules" | "rename-history" | "library-index";
export interface Deps {
  exists(path: string): Promise<boolean>;
  scan(folder: string): Promise<LibFile[]>;
  move(pairs: { from: string; to: string }[]): Promise<MoveResult[]>;
  load(name: StoreName): Promise<string | null>;
  save(name: StoreName, json: string): Promise<void>;
  /// 一覧や状態が変わった
  changed(): void;
}

export interface RnItem {
  id: string; path: string; channel: string;
  originalBase: string;        // いまの名前（拡張子・動画 ID なし）
  newBase: string;             // 新しい名前
  idSuffix: string;            // 「 [動画ID]」。更新のとき自動で付け直す
  ext: string; error?: string;
}
/// 書き換えの記録。1 曲は「チャンネルのフォルダ / 元の名前 → 新しい名前」
interface Pair { from: string; to: string }
export interface Batch { id: string; date: number; folder: string; pairs: Pair[] }

/// ファイル名の末尾の動画 ID（11 文字）。「題名[動画ID]」のように空白のないものもある
const ID_SUFFIX = / ?\[[A-Za-z0-9_-]{11}\]$/;
export function splitID(name: string): [string, string] {
  const m = name.match(ID_SUFFIX);
  return m ? [name.slice(0, m.index), m[0]] : [name, ""];
}
/// ファイル名の動画 ID。無ければ null
export const videoIDOf = (name: string) => splitID(name)[1].replace(/[ \[\]]/g, "") || null;

const cut = (p: string) => Math.max(p.lastIndexOf("/"), p.lastIndexOf("\\"));
const dirOf = (p: string) => p.slice(0, cut(p) + 1);   // 区切りも含む
export const isChanged = (i: RnItem) => i.newBase !== i.originalBase;
function fullBase(i: RnItem) {
  let b = i.newBase;
  if (i.idSuffix && b.endsWith(i.idSuffix)) b = b.slice(0, -i.idSuffix.length);   // 手で ID を書いてしまっても二重にしない
  return b + i.idSuffix;
}
export const newPath = (i: RnItem) => `${dirOf(i.path)}${fullBase(i)}.${i.ext}`;
const same = (p: string) => p.normalize("NFC").toLowerCase();
/// Mac で作った「カ＋濁点」の名前でも正規表現が効くよう、1 文字（NFC）にそろえる
const baseOf = (path: string) => splitID(path.slice(cut(path) + 1).replace(/\.[^.]*$/, "").normalize("NFC"));

export class RenameModel {
  items: RnItem[] = [];
  rules: CleanRule[] = defaultRules();
  scope = "";
  tidyUp = true;
  folder = "";
  ready = false;               // 一覧を 1 度でも出せたか
  refreshing = false;
  folderMissing = false;
  busy = "";                   // ファイル名を書き換えている間の案内
  status = "";
  error = "";
  history: Batch[] = [];
  private undoStack: { label: string; before: [RnItem, string][] }[] = [];
  private again = false;
  private indexJSON = "";
  private loaded: Promise<void> | null = null;
  private saving: Promise<void> = Promise.resolve();
  private deps: Deps;

  constructor(deps: Deps) { this.deps = deps; }

  // ---- 読み込み

  /// 前の一覧ですぐ出し、そのあとフォルダの中身と突き合わせる
  async open(folder: string) {
    await (this.loaded ??= this.loadStores());
    if (this.busy) return;
    if (folder !== this.folder) {
      this.folder = folder;
      this.items = []; this.undoStack = []; this.scope = ""; this.ready = false; this.status = "";
      try {
        const saved = JSON.parse(this.indexJSON || "null");
        if (saved?.folder === folder) this.setItems(saved.files.map((f: LibFile) => this.makeItem(f)));
      } catch { /* 読めなければフォルダから作り直す */ }
    }
    this.deps.changed();
    await this.refresh();
  }

  private async loadStores() {
    const read = async (n: StoreName) => { try { return await this.deps.load(n); } catch (e) { this.error = `読み込めません: ${e}`; return null; } };
    const parse = (s: string | null) => { try { return s ? JSON.parse(s) : null; } catch { return null; } };
    const [r, h, x] = await Promise.all([read("rename-rules"), read("rename-history"), read("library-index")]);
    const rules = parse(r), history = parse(h);
    if (Array.isArray(rules)) this.rules = rules.map((o) => newRule(o));
    if (Array.isArray(history)) this.history = history;
    this.indexJSON = x ?? "";
  }

  private makeItem(f: LibFile): RnItem {
    const [base, idSuffix] = splitID(f.name.normalize("NFC"));
    return { id: crypto.randomUUID(), path: f.path, channel: f.channel, originalBase: base, newBase: base, idSuffix, ext: f.ext };
  }

  /// フォルダを読み直して、増えた曲・消えた曲だけ直す。書きかけの新しい名前は残す
  async refresh() {
    if (!this.folder) return;
    if (this.refreshing || this.busy) { this.again = true; return; }
    this.refreshing = true;
    this.deps.changed();
    const folder = this.folder;
    try {
      const missing = !(await this.deps.exists(folder));
      const files = missing ? [] : await this.deps.scan(folder);
      // 読んでいる間に保存先が変わった・書き換えが始まったら、この一覧は使わない
      if (folder !== this.folder || this.busy) this.again = true;
      else {
        this.folderMissing = missing;
        if (!missing) {
          const old = new Map(this.items.map((i) => [i.path, i]));
          if (files.length !== old.size || files.some((f) => !old.has(f.path))) this.setItems(files.map((f) => old.get(f.path) ?? this.makeItem(f)));
          await this.saveIndex();
        }
        this.ready = true;
      }
    } catch (e) { this.error = `一覧を読めません: ${e}`; this.ready = true; }
    this.refreshing = false;
    this.deps.changed();
    if (this.again && !this.busy) { this.again = false; await this.refresh(); }
  }

  private setItems(list: RnItem[]) {
    const c = new Intl.Collator("ja", { numeric: true });
    this.items = list.sort((a, b) => a.channel !== b.channel
      ? (!a.channel !== !b.channel ? (a.channel ? -1 : 1) : c.compare(a.channel, b.channel))   // 直下は最後
      : c.compare(a.originalBase, b.originalBase));
    if (this.scope && !this.items.some((i) => i.channel === this.scope)) this.scope = "";
    this.ready = true;
    this.validate();
  }

  private async saveIndex() {
    const files: LibFile[] = this.items.map((i) => ({ path: i.path, channel: i.channel, name: i.path.slice(cut(i.path) + 1).replace(/\.[^.]*$/, ""), ext: i.ext }));
    const json = JSON.stringify({ folder: this.folder, files });
    if (json === this.indexJSON) return;
    this.indexJSON = json;
    try { await this.deps.save("library-index", json); } catch { this.indexJSON = ""; /* 次の機会に書く */ }
  }

  get channels() { return [...new Set(this.items.map((i) => i.channel))]; }
  get targets() { return this.items.filter((i) => !this.scope || i.channel === this.scope); }
  get changedCount() { return this.items.filter(isChanged).length; }
  get errorCount() { return this.items.filter((i) => i.error).length; }

  // ---- 新しい名前を作る

  private edit(label: string, list: RnItem[], make: (i: RnItem) => string) {
    if (this.busy) return;
    const before: [RnItem, string][] = [];
    for (const i of list) {
      const n = make(i);
      if (n !== i.newBase) { before.push([i, i.newBase]); i.newBase = n; }
    }
    this.status = before.length ? `${label}: ${before.length} 曲の名前を直しました（まだ書き換えていません）` : `${label}: 当てはまる曲はありません`;
    if (before.length) this.undoStack.push({ label, before });
    this.validate();
    this.deps.changed();
  }

  replace(search: string, repl: string, useRegex: boolean, ignoreCase: boolean) {
    this.error = "";
    const s = search.normalize("NFC");
    if (!s) return;
    let re: RegExp;
    try { re = compile(useRegex ? s : escapeRegex(s), ignoreCase); } catch (e) { this.error = `正規表現が読めません: ${e}`; this.deps.changed(); return; }
    const to = useRegex ? repl : escapeTemplate(repl);
    this.edit("置換", this.targets, (i) => i.newBase.replace(re, to));
  }

  run(rules: CleanRule[]) {
    this.error = "";
    const ready: [CleanRule, RegExp][] = [];
    for (const r of rules) {
      try { ready.push([r, compile(r.pattern, r.ignoreCase)]); } catch { this.error = `「${r.name}」の正規表現が読めません`; this.deps.changed(); return; }
    }
    this.edit("決まり", this.targets, (i) => applyRules(ready, i.newBase, i.channel, this.tidyUp));
  }
  runEnabled() { this.run(this.rules.filter((r) => r.enabled)); }

  /// 車のナビなどで化けそうな文字（⧸・絵文字・飾り文字など）を直す
  repairNames() { this.edit("化けそうな文字", this.targets, (i) => repair(i.newBase)); }
  get repairCount() { return this.targets.filter((i) => repair(i.newBase) !== i.newBase).length; }

  /// 決まりを試した結果（元 → 新）を数曲
  preview(rule: CleanRule, max = 4): [string, string][] {
    const re = compile(rule.pattern, rule.ignoreCase);
    const out: [string, string][] = [];
    for (const i of this.targets) {
      if (!applies(rule, i.channel)) continue;
      const n = applyRules([[rule, re]], i.newBase, i.channel, this.tidyUp);
      if (n !== i.newBase) out.push([i.newBase, n]);
      if (out.length === max) break;
    }
    return out;
  }

  phrases(): CommonPhrase[] {
    return this.channels.filter((c) => !this.scope || c === this.scope)
      .flatMap((c) => findPhrases(this.items.filter((i) => i.channel === c).map((i) => i.newBase), c));
  }

  get undoLabel() { return this.undoStack.slice(-1)[0]?.label ?? null; }
  undoEdit() {
    const last = this.busy ? undefined : this.undoStack.pop();
    if (!last) return;
    for (const [i, old] of last.before) i.newBase = old;
    this.status = "";
    this.validate();
    this.deps.changed();
  }
  resetAll() { this.edit("すべて元に戻す", this.items, (i) => i.originalBase); }
  /// 問題のある行だけ元の名前に戻す（残りは更新できるようになる）
  resetErrors() { this.edit("問題のある行を戻す", this.items, (i) => (i.error ? i.originalBase : i.newBase)); }

  // ---- 確認

  /// 変えた曲だけを見る。一覧にない同名のファイルは、更新のときに失敗として出る（上書きはしない）
  validate() {
    const changed = this.items.filter(isChanged);
    for (const i of this.items) i.error = undefined;
    if (!changed.length) return;
    const now = new Map(this.items.map((i) => [same(i.path), i]));
    const count = new Map<string, number>();
    for (const i of this.items) { const k = same(newPath(i)); count.set(k, (count.get(k) ?? 0) + 1); }
    for (const i of changed) {
      const name = i.newBase.trim(), k = same(newPath(i));
      if (!name) i.error = "名前が空です";
      else if (name.startsWith(".")) i.error = "先頭に . は使えません";
      else if (/[\\/:*?"<>|]/.test(name)) i.error = "\\ / : * ? \" < > | は使えません（全角に）";
      else if (count.get(k)! > 1) i.error = "同じフォルダに同じ名前があります";
      else if (now.has(k) && now.get(k) !== i) i.error = "その名前のファイルが既にあります";
    }
  }

  // ---- 決まり

  saveRules() { return this.store("rename-rules", this.rules, "決まり"); }
  /// 見つけた語の決まりは、カッコの決まりより先にかかるよう上に入れる（同じものがあれば足さない）
  addOnTop(list: CleanRule[]) {
    this.rules = [...list.filter((n) => !this.rules.some((r) => r.pattern === n.pattern && r.channel === n.channel)), ...this.rules];
    return this.saveRules();
  }
  /// 消してしまった最初の決まりを足し直す。自分で作ったものは残す
  restoreDefaults() {
    this.rules.push(...defaultRules().filter((d) => !this.rules.some((r) => r.pattern === d.pattern && !r.channel)));
    return this.saveRules();
  }

  /// 続けて書いても順番が入れ替わらないよう、1 つずつ書く
  private store(name: StoreName, value: unknown, label: string): Promise<boolean> {
    const json = JSON.stringify(value, null, name === "rename-rules" ? 2 : undefined);
    const p = this.saving.then(() => this.deps.save(name, json)).then(() => true, (e) => {
      this.error = `${label}を保存できません: ${e}`; this.deps.changed(); return false;
    });
    this.saving = p.then(() => {});
    return p;
  }

  // ---- 更新・元に戻す

  get lastBatch() { return this.history.filter((b) => b.folder === this.folder).pop() ?? null; }

  private putBatch(b: Batch) {
    const rest = this.history.filter((x) => x.id !== b.id);
    this.history = (b.pairs.length ? [...rest, b] : rest).slice(-30);
    return this.store("rename-history", this.history, "元に戻すための記録");
  }

  /// 変わった分だけ名前を変える。元に戻せるよう、始める前に記録を残す。戻り値は失敗した曲
  async commit(): Promise<string[]> {
    this.validate();
    const work = this.items.filter(isChanged).map((item) => ({ item, from: item.path, to: newPath(item) }));
    if (this.busy || !work.length || this.errorCount) return [];
    this.busy = "ファイル名を書き換えています…";
    this.deps.changed();
    const batch: Batch = { id: crypto.randomUUID(), date: Date.now(), folder: this.folder, pairs: work.map(({ from, to }) => ({ from, to })) };
    if (!(await this.putBatch(batch))) {
      this.history = this.history.filter((b) => b.id !== batch.id);
      this.busy = "";
      this.deps.changed();
      return [];
    }
    return this.moveAll(work, async (ok) => {
      for (const w of work) if (ok.has(w.from)) this.moved(w.item, w.to, false);
      await this.putBatch({ ...batch, pairs: batch.pairs.filter((p) => ok.has(p.from)) });
    }, "件の名前を変えました");
  }

  /// いちばん新しい更新を元のファイル名に戻す。続けて使えば、その前の回へさかのぼれる
  async undoCommit(): Promise<string[]> {
    const batch = this.lastBatch;
    if (this.busy || !batch) return [];
    this.busy = "元の名前に戻しています…";
    this.deps.changed();
    if (!(await this.deps.exists(this.folder).catch(() => false))) {
      this.busy = "";
      this.error = "保存先が見つかりません（ディスクはつながっていますか）";
      this.deps.changed();
      return [];
    }
    const items = new Map(this.items.map((i) => [i.path, i]));
    const work = [...batch.pairs].reverse().map((p) => ({ from: p.to, to: p.from }));
    return this.moveAll(work, async (ok) => {
      for (const w of work) { const i = items.get(w.from); if (i && ok.has(w.from)) this.moved(i, w.to, isChanged(i)); }
      await this.putBatch({ ...batch, pairs: [] });
    }, "件を元の名前に戻しました");
  }

  private moved(i: RnItem, path: string, keepEdit: boolean) {
    i.path = path;
    i.originalBase = baseOf(path)[0];
    if (!keepEdit) i.newBase = i.originalBase;   // 書きかけの名前は残す
  }

  private async moveAll(work: Pair[], done: (ok: Set<string>) => Promise<void>, label: string): Promise<string[]> {
    this.status = ""; this.error = "";
    let failed: string[] = [];
    try {
      const results = await this.deps.move(work.map(({ from, to }) => ({ from, to })));
      const ok = new Set(results.filter((r) => r.ok).map((r) => r.from));
      failed = results.filter((r) => !r.ok).map((r) => `${r.from.slice(cut(r.from) + 1)}: ${r.error}`);
      this.undoStack = [];
      await done(ok);
      this.status = `${ok.size} ${label}` + (failed.length ? `（${failed.length} 件は失敗）` : "");
    } catch (e) { this.error = `書き換えられませんでした: ${e}`; }
    this.busy = "";
    this.setItems([...this.items]);
    this.deps.changed();
    await this.refresh();
    return failed;
  }

  /// 検索・置換の欄から決まりを作る
  ruleFromSearch(search: string, repl: string, useRegex: boolean, ignoreCase: boolean): CleanRule {
    return newRule({
      name: repl ? `「${search}」→「${repl}」` : `「${search}」を削除`,
      pattern: useRegex ? search : escapeRegex(search), replacement: useRegex ? repl : escapeTemplate(repl),
      ignoreCase, channel: this.scope, enabled: true,
    });
  }
}
