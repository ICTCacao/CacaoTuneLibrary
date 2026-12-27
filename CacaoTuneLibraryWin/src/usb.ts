// 「USB にコピー」の中身（Mac 版 UsbModel.swift と同じ考え方）。画面にも Tauri にも触らない。
import { clean, describe, fileName, remaining } from "./cartext.ts";
import { splitID } from "./rename.ts";
import { composeMeta, forUsb, parseMeta } from "./tags.ts";

export interface SongFile { path: string; channel: string; name: string; ext: string; size: number; mtime: number }
export interface Volume { root: string; name: string; format: string; free: number }
export interface UsbDeps {
  volumes(): Promise<Volume[]>;
  songs(folder: string): Promise<SongFile[]>;
  list(root: string): Promise<{ files: { rel: string; size: number; mtime: number }[]; others: number }>;
  meta(path: string): Promise<string>;
  copy(a: { src: string; root: string; dir: string; name: string; meta: string | null }): Promise<void>;
  cleanParts(root: string, dirs: string[]): Promise<void>;
  remove(root: string, rels: string[]): Promise<{ rel: string; error: string | null }[]>;
  loadUnpicked(): Promise<string[]>;
  saveUnpicked(keys: string[]): Promise<void>;
  hasFfmpeg(): boolean;
  changed(): void;
}
export type State = "new" | "update" | "same" | "clash" | "copying" | "done" | "failed";
export interface UsbSong {
  id: string; path: string; channel: string; base: string; size: number; mtime: number;
  dir: string; name: string;           // USB でのフォルダ名とファイル名
  fixes: string[]; remaining: string[];
  pickKey: string;                     // 選択を覚えるキー（動画 ID があれば、名前を変えても同じ曲とわかる）
  picked: boolean; state: State; error?: string;
}
export interface UsbFile { rel: string; dir: string; name: string; size: number; mtime: number; inLibrary: boolean; checked: boolean }
export type Mode = "replaceAll" | "addNew";

export const relOf = (s: UsbSong) => (s.dir ? `${s.dir}/${s.name}` : s.name);
const key = (rel: string) => rel.normalize("NFC").toLowerCase();
const sum = (l: { size: number }[]) => l.reduce((a, x) => a + x.size, 0);
export const bytes = (n: number) => (n >= 1e9 ? `${(n / 1e9).toFixed(1)} GB` : n >= 1e6 ? `${(n / 1e6).toFixed(1)} MB` : `${Math.round(n / 1e3)} KB`);

export function makeSong(f: SongFile, unpicked: Set<string>): UsbSong {
  const full = f.name.normalize("NFC"), [base, suffix] = splitID(full), id = `${f.channel}/${f.name}.${f.ext}`.normalize("NFC");
  const texts = [full, f.channel.normalize("NFC")], pickKey = suffix.trim() || id;
  return {
    id, path: f.path, channel: f.channel, base, size: f.size, mtime: f.mtime,
    dir: f.channel ? fileName(f.channel) : "", name: `${fileName(full)}.${f.ext.toLowerCase()}`,
    fixes: [...new Set(texts.flatMap(describe))], remaining: [...new Set(texts.flatMap(remaining))],
    pickKey, picked: !unpicked.has(pickKey), state: "new",
  };
}

/// USB に同じ名前があれば「コピー済み」。保存先の曲のほうが新しければ「更新」
export function compare(songs: UsbSong[], files: UsbFile[]) {
  const on = new Map(files.map((f) => [key(f.rel), f])), count = new Map<string, number>();
  for (const s of songs) { const k = key(relOf(s)); count.set(k, (count.get(k) ?? 0) + 1); }
  for (const s of songs) {
    const k = key(relOf(s)), f = on.get(k);
    s.state = count.get(k)! > 1 ? "clash" : !f || f.size === 0 ? "new" : s.mtime > f.mtime + 3 ? "update" : "same";   // FAT の時刻は 2 秒刻み
  }
  for (const f of files) f.inLibrary = count.has(key(f.rel));
}

export class UsbModel {
  volumes: Volume[] = [];
  root = "";
  folder = "";
  songs: UsbSong[] = [];
  files: UsbFile[] = [];
  others = 0;                          // USB の中の、曲ではないファイル（触らない）
  scanning = false;
  working = "";                        // コピー中・削除中の見出し
  progress = { done: 0, total: 0 };
  result = "";
  error = "";                          // 調べられなかった理由
  failures: string[] = [];
  titleFromName = true;
  private generation = 0;
  private cancelled = false;
  private deps: UsbDeps;
  constructor(deps: UsbDeps) { this.deps = deps; }

  get volume() { return this.volumes.find((v) => v.root === this.root) ?? null; }
  get busy() { return this.scanning || !!this.working; }
  get onlyOnUsb() { return this.files.filter((f) => !f.inLibrary).length; }

  // ---- 調べる

  async scan(folder = this.folder) {
    if (this.working) return;
    const gen = ++this.generation;
    this.folder = folder;
    this.scanning = true; this.error = "";
    this.deps.changed();
    let songs: UsbSong[] = [], files: UsbFile[] = [], others = 0, volumes: Volume[] = [], root = this.root, error = "";
    try {
      volumes = await this.deps.volumes();
      if (!volumes.some((v) => v.root === root)) root = volumes.length === 1 ? volumes[0].root : "";
      const unpicked = new Set(await this.deps.loadUnpicked().catch(() => []));
      const c = new Intl.Collator("ja", { numeric: true });
      songs = (await this.deps.songs(folder)).map((f) => makeSong(f, unpicked)).sort((a, b) => c.compare(a.channel, b.channel) || c.compare(a.base, b.base));
      if (root) {
        const l = await this.deps.list(root);
        others = l.others;
        files = l.files.map((f) => {
          const n = f.rel.lastIndexOf("/");
          return { ...f, dir: n < 0 ? "" : f.rel.slice(0, n), name: f.rel.slice(n + 1), inLibrary: false, checked: false };
        }).sort((a, b) => c.compare(a.dir, b.dir) || c.compare(a.name, b.name));
      }
      compare(songs, files);
    } catch (e) { error = String(e); }
    if (gen !== this.generation) return;
    Object.assign(this, { songs, files, others, volumes, root, error, scanning: false });
    this.deps.changed();
  }

  // ---- 選ぶ（外した曲だけを覚える。新しい曲は選ばれた状態で出る）

  async pick(list: UsbSong[], on: boolean) {
    if (this.working) return;
    for (const s of list) s.picked = on;
    this.deps.changed();
    try {
      // いま一覧に無い曲（別の保存先など）の選択も残す
      const set = new Set(await this.deps.loadUnpicked());
      for (const s of this.songs) if (s.picked) set.delete(s.pickKey); else set.add(s.pickKey);
      await this.deps.saveUnpicked([...set]);
    } catch (e) { this.result = `選択を覚えられませんでした: ${e}`; this.deps.changed(); }
  }

  jobs(mode: Mode) { return this.songs.filter((s) => s.picked && s.state !== "clash" && (mode === "replaceAll" || s.state !== "same")); }

  /// コピーを始められない理由
  problem(mode: Mode): string {
    if (this.error) return this.error;
    if (!this.volume) return this.volumes.length ? "USB メモリを選んでください" : "USB メモリをつないで「調べ直す」を押してください";
    if (!this.deps.hasFfmpeg()) return "ffmpeg がありません（「GitHub から用意する」を押してください）";
    const j = this.jobs(mode);
    if (!j.length) return "コピーする曲がありません";
    const need = sum(j) * 1.02 + 2e7, free = this.volume.free + (mode === "replaceAll" ? sum(this.files) : 0);
    return need > free ? `USB の空きが足りません（必要 ${bytes(need)}・空き ${bytes(free)}）` : "";
  }

  // ---- コピー

  async start(mode: Mode) {
    if (this.busy || this.problem(mode)) return;
    const root = this.root, jobs = this.jobs(mode), old = mode === "replaceAll" ? this.files : [];
    this.begin(old.length ? "準備中" : "コピー中", jobs.length);
    let fails: string[] = [], text = "";
    try {
      // 消す前に、元の曲がいまもそろっているか確かめる（ディスクが外れていたら何も消さない）
      const now = new Set((await this.deps.songs(this.folder)).map((f) => f.path));
      const missing = jobs.filter((s) => !now.has(s.path));
      if (missing.length) { fails = missing.map((s) => s.base); text = `元の曲が ${missing.length} 曲見つからないため、何もせずに止めました`; return; }
      if (old.length) {
        fails = await this.removeAll(old, root);
        if (this.cancelled || fails.length) { text = this.cancelled ? "中止しました（コピーはしていません）" : "消せない曲があったので、コピーせずに止めました"; return; }
      }
      this.working = "コピー中"; this.progress = { done: 0, total: jobs.length };
      await this.deps.cleanParts(root, [...new Set(jobs.map((s) => s.dir))]);
      let next = 0, ok = 0;
      const worker = async () => {
        while (!this.cancelled && next < jobs.length) {
          const s = jobs[next++];
          s.state = "copying"; this.deps.changed();
          try {
            const t = forUsb(parseMeta(await this.deps.meta(s.path)), this.titleFromName ? clean(s.base) : undefined);
            await this.deps.copy({ src: s.path, root, dir: s.dir, name: s.name, meta: t.list.length ? composeMeta(t.tags) : null });
            s.state = "done"; ok++;
          } catch (e) { s.state = "failed"; s.error = String(e); fails.push(`${s.base}: ${e}`); }
          this.progress.done++; this.deps.changed();
        }
      };
      await Promise.all([worker(), worker(), worker()]);
      text = (this.cancelled ? `中止しました（${ok} 曲はコピー済み）` : `${ok} 曲をコピーして、書き込んだ中身を確かめました`) + (fails.length ? `・${fails.length} 曲は失敗` : "");
    } catch (e) { text = `止まりました: ${e}`; fails.push(String(e)); }
    finally { await this.finish(text, fails); }
  }

  stop() { this.cancelled = true; }

  // ---- 掃除

  async remove(list: UsbFile[]) {
    if (this.busy || !list.length) return;
    this.begin("USB の曲を削除中", list.length);
    let fails: string[] = [], text = "";
    try {
      fails = await this.removeAll(list, this.root);
      text = `${this.cancelled ? "中止しました。" : ""}USB から ${this.progress.done - fails.length} 曲を消しました` + (fails.length ? `・${fails.length} 曲は失敗` : "");
    } catch (e) { text = `消せませんでした: ${e}`; fails = [String(e)]; }
    await this.finish(text, fails);
  }

  private async removeAll(list: UsbFile[], root: string): Promise<string[]> {
    this.working = "USB の曲を削除中"; this.progress = { done: 0, total: list.length };
    const fails: string[] = [];
    for (let i = 0; i < list.length && !this.cancelled; i += 20) {
      const part = list.slice(i, i + 20);
      for (const r of await this.deps.remove(root, part.map((f) => f.rel))) if (r.error) fails.push(`${r.rel}: ${r.error}`);
      this.progress.done += part.length; this.deps.changed();
    }
    return fails;
  }

  private begin(label: string, total: number) {
    this.cancelled = false; this.working = label; this.progress = { done: 0, total }; this.result = ""; this.failures = [];
    this.deps.changed();
  }
  private async finish(text: string, fails: string[]) {
    this.working = ""; this.result = text; this.failures = fails;
    await this.scan();
  }
}
