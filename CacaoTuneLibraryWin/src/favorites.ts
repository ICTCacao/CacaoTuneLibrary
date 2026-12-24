// お気に入りチャンネルの登録と新着の判定（Mac 版 Favorites.swift / ChannelFolders.swift と同じ考え方）。
// 画面にも Tauri にも触らない。外の仕事（yt-dlp の起動・ファイルの読み書き）は Deps で受け取る。

/// 最新一覧の 1 本
export interface ChannelVideo {
  id: string; title: string;
  duration: number | null; viewCount: number | null;
  liveStatus: string | null; availability: string | null;
  date: string | null;         // YYYYMMDD。YouTube の「3 日前」から計算した、おおよその日付
}
/// 登録したチャンネル
export interface FavoriteChannel {
  id: string;                  // チャンネル ID（UC…）
  name: string;
  folder: string | null;       // 保存先のフォルダ名（フォルダから登録したとき）
  latest: ChannelVideo[];      // 前回の確認で取れた一覧（新しい順）
  seen: string[];              // 一度でも一覧に出た動画。ここに無いものが次の確認で「新着」になる
  pending: string[];           // 新着のうち、まだ保存も見送りもしていないもの
  lastChecked: number | null;
}
export interface Captured { code: number | null; output: string }
export interface Deps {
  /// yt-dlp を動かして出力を返す
  ytdlp(args: string[]): Promise<Captured>;
  /// 保存先のそのフォルダにある曲の動画 ID
  folderVideoIDs(folder: string): Promise<string[]>;
  folderName(channel: string): string;
  humanize(msg: string): string;
  load(): Promise<string | null>;
  save(json: string): Promise<void>;
  changed(): void;
}

export const videoURL = (id: string) => `https://www.youtube.com/watch?v=${id}`;
export const channelURL = (id: string) => `https://www.youtube.com/channel/${id}`;

/// まだ保存できない理由（公開前・配信中・メンバー限定）。保存できるなら null
export function blockedReason(v: ChannelVideo): string | null {
  if (v.liveStatus === "is_upcoming") return "公開前";
  if (v.liveStatus === "is_live" || v.liveStatus === "post_live") return "配信中";
  if (v.availability === "subscriber_only" || v.availability === "premium_only") return "メンバー限定";
  if (v.availability === "needs_auth" || v.availability === "private") return "見られません";
  return null;
}

/// yt-dlp の --print の 1 行「ITEM\t…」から
export function parseVideo(line: string): ChannelVideo | null {
  const f = line.split("\t");
  if (f.length < 8 || f[0] !== "ITEM" || !f[1]) return null;
  const text = (s: string) => (s === "" || s === "NA" ? null : s);
  const num = (s: string) => (s !== "" && Number.isFinite(Number(s)) ? Math.trunc(Number(s)) : null);
  return {
    id: f[1], title: text(f[2]) ?? f[1], duration: num(f[3]), viewCount: num(f[4]),
    liveStatus: text(f[5]), availability: text(f[6]), date: text(f[7]),
  };
}

/// 登録したときの一覧を取り込む。
/// 保存先に曲があるチャンネルは、保存済みのいちばん新しい曲より後に出たものを新着にする。
/// 曲が無ければ、いま出ている動画はすべて「見た」ことにして、これ以降のものを新着にする
export function startChannel(c: FavoriteChannel, fetched: ChannelVideo[], saved: Set<string>) {
  const ready = fetched.filter((v) => !blockedReason(v)).map((v) => v.id);
  c.pending = ready.slice(0, Math.max(0, ready.findIndex((id) => saved.has(id))));
  c.seen = ready;
  c.latest = fetched;
  c.lastChecked = Date.now();
}

/// 確認で取れた一覧を取り込む。
/// 新着 = まだ見ていない動画のうち、見たことのある動画より上（新しい側）にあるもの。
/// 下にあるものは、一覧を長く取ったために出てきた昔の動画なので新着にしない。
export function mergeChannel(c: FavoriteChannel, fetched: ChannelVideo[], saved: Set<string>) {
  const ready = fetched.filter((v) => !blockedReason(v)).map((v) => v.id);   // 公開前・配信中は、見られるようになってから新着にする
  const seen = new Set(c.seen);
  const pending = new Set(c.pending);
  let last = ready.length;
  for (let i = ready.length - 1; i >= 0; i--) if (seen.has(ready[i])) { last = i; break; }
  for (const id of ready.slice(0, last)) if (!seen.has(id) && !saved.has(id)) pending.add(id);
  ready.forEach((id) => seen.add(id));
  // まだ保存していない新着は、一覧から押し出されても残す
  const ids = new Set(fetched.map((v) => v.id));
  c.latest = [...fetched, ...c.latest.filter((v) => pending.has(v.id) && !ids.has(v.id))];
  c.seen = [...seen];
  c.pending = [...pending];
  c.lastChecked = Date.now();
}

// ---------------------------------------------------------------- 入力の読み取り
export type Target = { kind: "id"; id: string } | { kind: "channel"; url: string } | { kind: "content"; url: string };
const isChannelID = (s: string) => /^UC[A-Za-z0-9_-]{22}$/.test(s);
function encode(s: string): string {
  let plain = s;
  try { plain = decodeURIComponent(s); } catch { /* % が混ざっているだけなら、そのまま */ }
  return encodeURIComponent(plain.normalize("NFC")).replace(/%40/g, "@");
}
export function parseTarget(input: string): Target | null {
  let s = input.trim();
  if (isChannelID(s)) return { kind: "id", id: s };
  if (/^@[^\s/]+$/.test(s)) return { kind: "channel", url: "https://www.youtube.com/" + encode(s) };
  if (/\s/.test(s)) return null;
  if (!s.includes("://")) s = "https://" + s;
  let u: URL;
  try { u = new URL(s); } catch { return null; }
  const host = u.hostname.toLowerCase();
  if (host === "youtu.be") return { kind: "content", url: s };
  if (host !== "youtube.com" && !host.endsWith(".youtube.com")) return null;
  const path = u.pathname.split("/").filter(Boolean);
  const head = path[0] ? (() => { try { return decodeURIComponent(path[0]); } catch { return path[0]; } })() : "";
  if (/^@./.test(head)) return { kind: "channel", url: "https://www.youtube.com/" + encode(head) };
  if (head === "channel" && isChannelID(path[1] ?? "")) return { kind: "id", id: path[1] };
  if ((head === "c" || head === "user") && path[1]) return { kind: "channel", url: `https://www.youtube.com/${head}/${encode(path[1])}` };
  if (["watch", "playlist", "shorts", "live"].includes(head)) return { kind: "content", url: s };
  return null;
}

// ---------------------------------------------------------------- 登録と確認
const PAGE = 30, MAX = 200;
const NO_VIDEOS_TAB = "動画がありません";
const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e));

export class Favorites {
  channels: FavoriteChannel[] = [];
  saved = new Set<string>();           // このアプリで保存した動画の ID（URL や検索から保存したものも含む）
  checking: string | null = null;      // 確認中のチャンネル名
  adding: string | null = null;        // 登録中のチャンネル名
  addError: string | null = null;
  errors = new Map<string, string>();  // 確認できなかったチャンネル → 理由
  private unreadable = false;          // 登録を読めなかった。上書きして消さないように、書き込まない
  private writing: Promise<void> = Promise.resolve();
  private d: Deps;
  constructor(d: Deps) { this.d = d; }

  async load() {
    let s: string | null;
    try { s = await this.d.load(); } catch (e) { this.unreadable = true; this.addError = `お気に入りを読めません: ${errorText(e)}`; return; }
    if (!s) return;
    const o = JSON.parse(s);
    this.channels = o.channels;
    this.saved = new Set(o.saved);
  }
  /// 書き込みは順番に（前の書き込みを追い越さない）
  private store(): Promise<void> {
    if (this.unreadable) return Promise.resolve();
    const json = JSON.stringify({ channels: this.channels, saved: [...this.saved] });
    this.writing = this.writing.then(() => this.d.save(json)).catch((e) => {
      this.addError = `お気に入りを書き込めません: ${errorText(e)}`;
      this.d.changed();
    });
    return this.writing;
  }

  has(id: string | null | undefined): boolean { return !!id && this.channels.some((c) => c.id === id); }
  newVideos(c: FavoriteChannel): ChannelVideo[] { const p = new Set(c.pending); return c.latest.filter((v) => p.has(v.id)); }

  /// 保存先のフォルダのうち、まだ登録していないもの
  unregistered(folders: string[]): string[] {
    const names = new Set(this.channels.flatMap((c) => [c.folder, this.d.folderName(c.name)]));
    return folders.filter((f) => !names.has(f));
  }

  /// チャンネルの URL・@ハンドル・動画の URL・チャンネル ID から登録する。登録できた（済みの）チャンネル ID を返す
  async add(input: string): Promise<string | null> {
    if (this.adding != null) return null;
    this.addError = null;
    const target = parseTarget(input);
    if (!target) {
      this.addError = "チャンネルの URL か @ハンドル、またはそのチャンネルの動画の URL を入れてください";
      this.d.changed();
      return null;
    }
    this.adding = "チャンネル";
    this.d.changed();
    try {
      const { id, name } = await this.resolve(target);
      const known = this.channels.find((c) => c.id === id);
      if (known) this.addError = `「${known.name}」はもう登録してあります`;
      else await this.register(id, name, null, null);
      return id;
    } catch (e) {
      this.addError = errorText(e);
      return null;
    } finally {
      this.adding = null;
      this.d.changed();
    }
  }

  /// 保存先のフォルダ（チャンネル名）から登録する。チャンネルは、中の曲の動画 ID から調べる
  async addFolders(folders: string[]) {
    if (this.adding != null || folders.length === 0) return;
    this.addError = null;
    const failures: string[] = [];
    for (const name of folders) {
      this.adding = name;
      this.d.changed();
      try {
        const ids = await this.d.folderVideoIDs(name);
        const found = await this.resolveFolder(name, ids);
        const known = this.channels.find((c) => c.id === found.id);
        if (known) { known.folder = name; this.store(); }   // 名前の変わったチャンネル。フォルダだけ結び付ける
        else await this.register(found.id, found.name, name, ids);
      } catch (e) { failures.push(`${name}（${errorText(e)}）`); }
    }
    this.adding = null;
    if (failures.length) this.addError = "登録できませんでした: " + failures.join("、");
    this.d.changed();
  }

  private async register(id: string, name: string | null, folder: string | null, savedIDs: string[] | null) {
    let r = await this.latest(id, PAGE);
    const c: FavoriteChannel = { id, name: name ?? r.name ?? id, folder, latest: [], seen: [], pending: [], lastChecked: null };
    const ids = new Set(savedIDs ?? await this.d.folderVideoIDs(this.d.folderName(c.name)));
    // 保存した曲が最新 30 本に無ければ、もっと前まで見て、どこまで保存したかを探す
    if (ids.size && r.videos.length >= PAGE && !r.videos.some((v) => ids.has(v.id))) r = await this.latest(id, MAX);
    if (this.has(id)) return;
    startChannel(c, r.videos, new Set([...ids, ...this.saved]));
    ids.forEach((x) => this.saved.add(x));
    this.channels.push(c);
    this.channels.sort((a, b) => a.name.localeCompare(b.name, "ja", { numeric: true }));
    await this.store();
  }

  remove(id: string) {
    this.channels = this.channels.filter((c) => c.id !== id);
    this.errors.delete(id);
    this.store();
    this.d.changed();
  }

  /// 新着を確認する（保存はしない）
  async check(only?: string) {
    const targets = this.channels.filter((c) => !only || c.id === only);
    if (this.checking != null || targets.length === 0) return;
    for (const c of targets) {
      this.checking = c.name;
      this.d.changed();
      try {
        let v = (await this.latest(c.id, PAGE)).videos;
        // 久しぶりで 30 本では前回に届かないときだけ、多めに取り直す
        if (v.length >= PAGE && c.seen.length && !v.some((x) => c.seen.includes(x.id))) v = (await this.latest(c.id, MAX)).videos;
        this.errors.delete(c.id);
        mergeChannel(c, v, this.saved);
      } catch (e) {
        if (this.has(c.id)) this.errors.set(c.id, errorText(e));
      }
    }
    this.checking = null;
    this.store();
    this.d.changed();
  }

  /// 保存できた動画を新着から外す（失敗・中止したものは新着のまま残る）
  markSaved(ids: string[]) {
    if (ids.length === 0) return;
    ids.forEach((id) => this.saved.add(id));
    this.skip(ids);
  }
  /// 保存しないで新着から外す
  skip(ids: string[]) {
    for (const c of this.channels) c.pending = c.pending.filter((id) => !ids.includes(id));
    this.store();
    this.d.changed();
  }

  // ---------------------------------------------------------------- yt-dlp
  private async run(args: string[]): Promise<string[]> {
    const r = await this.d.ytdlp(args);
    const lines = r.output.split(/\r?\n/);
    if (r.code === 0) return lines;
    const raw = lines.filter((l) => l.startsWith("ERROR:")).pop() ?? "確認できませんでした";
    throw new Error(raw.includes("does not have a videos tab") ? NO_VIDEOS_TAB : raw.includes("404") ? "チャンネルが見つかりません" : this.d.humanize(raw));
  }

  private async resolve(t: Target): Promise<{ id: string; name: string | null }> {
    if (t.kind === "id") return { id: t.id, name: null };
    const args = t.kind === "channel"
      ? ["-I", "1", "--print", "playlist:CH\t%(channel_id|)s\t%(channel,uploader|)s", "--", t.url]
      : ["-I", "1", "--no-playlist", "--print", "CH\t%(channel_id,playlist_channel_id|)s\t%(channel,uploader|)s", "--", t.url];
    for (const line of await this.run(args)) {
      const f = line.split("\t");
      if (f[0] === "CH" && isChannelID(f[1] ?? "")) return { id: f[1], name: f[2] || null };
    }
    throw new Error("チャンネルが見つかりません");
  }

  /// 消えた動画もあるので 5 曲まで試し、名前の合うものを優先する
  private async resolveFolder(folder: string, ids: string[]) {
    if (ids.length === 0) throw new Error("曲から動画の URL が分かりません");
    let other: { id: string; name: string | null } | null = null;
    let last: unknown = null;
    for (const v of ids.slice(-5)) {
      try {
        const r = await this.resolve({ kind: "content", url: videoURL(v) });
        if (r.name && this.d.folderName(r.name) === folder) return r;
        other ??= r;      // チャンネル名が変わった場合など
      } catch (e) { last = e; }
    }
    if (other) return other;
    throw last;
  }

  /// 最新の動画を新しい順に count 本まで
  private async latest(id: string, count: number): Promise<{ name: string | null; videos: ChannelVideo[] }> {
    const tab = `${channelURL(id)}/videos`;   // 「動画」タブ（ショートは入らない）
    const args = [
      "-I", `1:${count}`, "--extractor-args", "youtubetab:approximate_date",
      "--print", "playlist:CH\t%(channel,uploader|)s",
      "--print", "ITEM\t%(id)s\t%(title)s\t%(duration|)s\t%(view_count|)s\t%(live_status|)s\t%(availability|)s\t%(upload_date|)s", "--",
    ];
    // ふつうに取ると題名が英語に自動翻訳され、日本語（lang=ja）で取ると日付と再生数が読めない。
    // 両方を同時に取り、題名だけ日本語のほうを使う（取れなければ元のまま）
    const titles = this.run(["-I", `1:${count}`, "--extractor-args", "youtube:lang=ja", "--print", "T\t%(id)s\t%(title)s", "--", tab])
      .then((lines) => new Map(lines.map((l) => l.split("\t")).filter((f) => f[0] === "T" && f[2] && f[2] !== "NA").map((f) => [f[1], f.slice(2).join("\t")] as const)))
      .catch(() => new Map<string, string>());
    let lines: string[];
    try {
      lines = await this.run([...args, tab]);
    } catch (e) {
      if (errorText(e) !== NO_VIDEOS_TAB) throw e;
      // ショートや配信だけのチャンネルは「動画」タブが無いので、アップロードの再生リスト（UU…）を見る。
      // YouTube Music の自動生成チャンネル（Topic）にはそれも無く、最新の一覧を取る方法がない
      try { lines = await this.run([...args, `https://www.youtube.com/playlist?list=UU${id.slice(2)}`]); }
      catch (e2) {
        if (errorText(e2).includes("does not exist")) throw new Error("最新の動画の一覧がないチャンネルです（YouTube Music の自動生成チャンネルなど）");
        throw e2;
      }
    }
    const ja = await titles;
    const videos = lines.map(parseVideo).filter((v) => v != null).map((v) => ({ ...v, title: ja.get(v.id) ?? v.title }));
    return { name: lines.find((l) => l.startsWith("CH\t"))?.slice(3) || null, videos };
  }
}
