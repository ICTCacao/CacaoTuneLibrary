// CacaoTuneLibrary Windows 版の画面。yt-dlp の起動・ファイル操作は Rust 側（src-tauri/src/lib.rs）に頼む。
// 考え方は Mac 版（../CacaoTuneLibrary/*.swift）と同じ。yt-dlp に渡す引数も同じ。
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { sep } from "@tauri-apps/api/path";
import { open as openDialog, ask, message } from "@tauri-apps/plugin-dialog";
import { openPath, openUrl } from "@tauri-apps/plugin-opener";
import { readText } from "@tauri-apps/plugin-clipboard-manager";

import { Favorites, blockedReason, channelURL, videoURL, type ChannelVideo, type FavoriteChannel } from "./favorites";
import { compile, isLikely, newRule, phraseRule, type CleanRule, type CommonPhrase } from "./cleaner";
import { bindUsbAndTags, closeTags, isWorking, openTags, openUsb } from "./usbview";
import { RenameModel, isChanged, videoIDOf, type LibFile, type RnItem } from "./rename";

// ---------------------------------------------------------------- 設定
type CoverMode = "pad" | "crop" | "none";
type Format = "m4a" | "mp3";
interface Settings {
  folder: string;
  format: Format;
  coverMode: CoverMode;
  keepThumbnail: boolean;
  wholePlaylist: boolean;
  idInFilename: boolean;
  channelFolders: boolean;
  albumName: string;
  checkFavorites: boolean;
  ytdlpPath: string;
  ffmpegPath: string;
}
const DEFAULTS: Settings = {
  folder: "", format: "m4a", coverMode: "pad", keepThumbnail: false, wholePlaylist: false,
  idInFilename: false, channelFolders: true, albumName: "CacaoTuneLibrary", checkFavorites: true, ytdlpPath: "", ffmpegPath: "",
};
let settings: Settings = loadSettings();
function loadSettings(): Settings {
  try { return { ...DEFAULTS, ...JSON.parse(localStorage.getItem("settings") ?? "{}") }; } catch { return { ...DEFAULTS }; }
}
function saveSettings() { localStorage.setItem("settings", JSON.stringify(settings)); }

const SEP = sep();
function dirname(p: string): string { const i = Math.max(p.lastIndexOf("/"), p.lastIndexOf("\\")); return i < 0 ? "" : p.slice(0, i); }
function basename(p: string): string { const i = Math.max(p.lastIndexOf("/"), p.lastIndexOf("\\")); return p.slice(i + 1); }
function abbreviate(p: string): string { return p.length > 48 ? "…" + p.slice(-46) : p; }
function esc(s: string): string {
  return s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c] as string));
}

// ---------------------------------------------------------------- 道具
interface ToolStatus { ytdlp: string | null; ffmpeg: string | null; deno: string | null; version: string | null; tools_dir: string; can_install: boolean }
let tools: ToolStatus = { ytdlp: null, ffmpeg: null, deno: null, version: null, tools_dir: "", can_install: false };
let installing = false;
let installMessage = "";

async function refreshTools() {
  tools = await invoke<ToolStatus>("tool_status", { ytdlpPath: settings.ytdlpPath, ffmpegPath: settings.ffmpegPath });
  renderFooter();
  renderToolDetail();
  pump();
}
const toolsReady = () => !!tools.ytdlp && !!tools.ffmpeg;

async function installTools() {
  if (installing) return;
  installing = true;
  installMessage = "準備を始めます…";
  renderFooter();
  try {
    tools = await invoke<ToolStatus>("install_tools");
    installMessage = "";
    await message("yt-dlp・ffmpeg・deno を用意しました。", { title: "CacaoTuneLibrary" });
  } catch (e) {
    installMessage = "";
    await message(String(e), { title: "用意できませんでした", kind: "error" });
  } finally {
    installing = false;
    renderFooter();
    renderToolDetail();
    pump();
  }
}

// ---------------------------------------------------------------- ジョブ
type JobState =
  | { kind: "waiting" }
  | { kind: "running"; phase: string }
  | { kind: "done" }
  | { kind: "failed"; msg: string }
  | { kind: "cancelled" };

class Job {
  id = crypto.randomUUID();
  title?: string;
  uploader?: string;
  channelID?: string;          // お気に入りに登録するとき使う
  playlistTitle?: string;
  itemIndex?: number;
  itemCount?: number;
  state: JobState = { kind: "waiting" };
  progress = 0;
  files: string[] = [];
  videoIDs: string[] = [];     // 保存できた動画の ID
  thumb?: string;
  log: string[] = [];
  errorCount = 0;
  lastError?: string;
  constructor(public url: string) {}
  get isActive() { return this.state.kind === "waiting" || this.state.kind === "running"; }
  get displayTitle() { return this.playlistTitle ?? this.title ?? this.url; }
  get itemText() { return this.itemIndex && this.itemCount && this.itemCount > 1 ? `${this.itemIndex}/${this.itemCount} 曲目` : null; }
  get statusText(): string {
    switch (this.state.kind) {
      case "waiting": return "待機中";
      case "running": return this.itemText ? `${this.itemText}　${this.state.phase}` : this.state.phase;
      case "done":
        if (this.errorCount > 0) return `完了（${this.files.length} 曲、${this.errorCount} 曲は保存できず）`;
        return this.files.length > 1 ? `完了（${this.files.length} 曲）` : "完了";
      case "failed": return `失敗: ${this.state.msg}`;
      case "cancelled": return "中止";
    }
  }
}

const jobs: Job[] = [];
let current: Job | null = null;

function extractURLs(text: string): string[] {
  const out: string[] = [];
  for (let raw of text.split(/\s+/)) {
    if (!raw) continue;
    if (!raw.includes("://")) {
      if (/^(youtu\.be\/|(www\.|music\.)?youtube\.com\/)/.test(raw)) raw = "https://" + raw; else continue;
    }
    try { new URL(raw); } catch { continue; }
    if (!out.includes(raw)) out.push(raw);
  }
  return out;
}

function enqueue(url: string) {
  if (jobs.some((j) => j.url === url && j.isActive)) return;
  const job = new Job(url);
  jobs.unshift(job);   // 新しいものを上に
  renderJobs();
  prefetch(job);
  pump();
}
/// 入力欄の Enter。URL なら追加、URL でない文字なら YouTube を検索する
function addFromText() {
  const urls = extractURLs(urlInput.value);
  if (urls.length === 0) {
    const q = urlInput.value.trim();
    if (q) { urlInput.value = ""; updateAddButton(); openSearch(q); }
    return;
  }
  urlInput.value = "";
  updateAddButton();
  urls.forEach(enqueue);
}
async function addFromClipboard() {
  try {
    const t = await readText();
    const urls = extractURLs(t ?? "");
    if (urls.length === 0) { urlInput.focus(); return; }
    urls.forEach(enqueue);
  } catch {
    urlInput.focus();
  }
}

// ---------------------------------------------------------------- yt-dlp の引数（Mac 版 Downloader.arguments と同じ）
const SQUARE_CROP_PPA = `ThumbnailsConvertor+ffmpeg_o:-c:v mjpeg -vf crop="'if(gt(ih,iw),iw,ih)':'if(gt(iw,ih),ih,iw)'"`;
const SQUARE_PAD_PPA = `ThumbnailsConvertor+ffmpeg_o:-c:v mjpeg -vf "split[o][b];[b]scale='max(iw,ih)':'max(iw,ih)',gblur=sigma=40,eq=brightness=-0.08[bg];[bg][o]overlay=(W-w)/2:(H-h)/2"`;

function downloadArgs(url: string): string[] {
  const a: string[] = [
    "--no-update", "--no-colors", "--encoding", "utf-8", "--newline", "--progress", "--no-simulate",
    "--print", "before_dl:TITLE\t%(title)s",
    "--print", "before_dl:UPLOADER\t%(uploader,channel)s",
    "--print", "before_dl:ITEM\t%(playlist_index|)s\t%(playlist_count|)s\t%(playlist_title|)s",
    "--print", "after_move:FILE\t%(filepath)s",
    "--print", "after_move:ID\t%(id)s",
    "--no-write-playlist-metafiles",
    "-x", "--audio-format", settings.format,
    "--embed-metadata", "--embed-thumbnail", "--convert-thumbnails", "jpg",
    "--ffmpeg-location", dirname(tools.ffmpeg!),
    "-o", settings.folder + SEP
      + (settings.channelFolders ? `%(uploader,channel|その他)s${SEP}` : "")
      + (settings.idInFilename ? "%(title)s [%(id)s].%(ext)s" : "%(title)s.%(ext)s"),
  ];
  if (settings.keepThumbnail) a.push("--write-thumbnail");
  if (settings.format === "mp3") a.push("--audio-quality", "0");
  // アルバム名: タグを埋め込む後処理の最後に -metadata album=… を足す（shlex で分けられるので ' で囲む）
  const album = settings.albumName.trim();
  if (album) a.push("--ppa", `Metadata:-metadata '${`album=${album}`.replace(/'/g, `'"'"'`)}'`);
  if (settings.coverMode === "pad") a.push("--ppa", SQUARE_PAD_PPA);
  if (settings.coverMode === "crop") a.push("--ppa", SQUARE_CROP_PPA);
  if (tools.deno) a.push("--js-runtimes", `deno:${tools.deno}`);
  a.push(settings.wholePlaylist ? "--yes-playlist" : "--no-playlist", "--", url);
  return a;
}

function humanize(msg: string): string {
  const m = msg.toLowerCase();
  if (m.includes("is not a valid url") || m.includes("unsupported url")) return "URL として読めません";
  if (m.includes("video unavailable") || m.includes("private video")) return "この動画は見られません（非公開・削除など）";
  if (m.includes("sign in")) return "ログインが必要な動画です";
  if (m.includes("ffmpeg") || m.includes("ffprobe")) return "ffmpeg が見つかりません（設定で用意してください）";
  if (m.includes("unable to download") || m.includes("network") || m.includes("resolve")) return "ネットワークにつながりません";
  if (m.includes("requested format is not available")) return "音声の形式が取り出せません（yt-dlp を更新すると直ることが多い）";
  if (m.includes("nsig") || m.includes("signature") || m.includes("player") || m.includes("javascript runtime")) return "YouTube 側が変わりました（yt-dlp を更新するか、deno を用意してください）";
  return msg.length > 120 ? msg.slice(0, 120) + "…" : msg;
}

/// 1 行を解釈してジョブに反映（Mac 版 Downloader.apply と同じ）
function applyLine(job: Job, t: string) {
  job.log.push(t);
  if (job.log.length > 400) job.log.splice(0, job.log.length - 400);
  let m: RegExpMatchArray | null;
  if (t.startsWith("TITLE\t")) {
    job.title = t.slice(6); job.progress = 0; job.state = { kind: "running", phase: "取得中" };
  } else if (t.startsWith("UPLOADER\t")) {
    const u = t.slice(9); job.uploader = u === "NA" || !u ? undefined : u;
  } else if (t.startsWith("ITEM\t")) {
    const p = t.slice(5).split("\t");
    job.itemIndex = parseInt(p[0]) || undefined; job.itemCount = parseInt(p[1]) || undefined;
    if (p[2]) job.playlistTitle = p[2];
  } else if (t.startsWith("FILE\t")) {
    job.files.push(t.slice(5)); job.progress = 1; job.state = { kind: "running", phase: "保存中" };
  } else if (t.startsWith("ID\t")) {
    job.videoIDs.push(t.slice(3));
  } else if ((m = t.match(/^\[download\]\s+([\d.]+)%/))) {
    job.progress = Math.min(1, parseFloat(m[1]) / 100); job.state = { kind: "running", phase: "取得中" };
  } else if (t.startsWith("[download]") && t.includes("already been downloaded")) {
    job.progress = 1; job.state = { kind: "running", phase: "すでに保存済み" };
  } else if (t.startsWith("[ExtractAudio]")) {
    job.state = { kind: "running", phase: settings.format === "mp3" ? "mp3 に変換中" : "音声を取り出し中" };
  } else if (t.startsWith("[ThumbnailsConvertor]")) {
    job.state = { kind: "running", phase: "カバー画像を整え中" };
  } else if (t.startsWith("[EmbedThumbnail]")) {
    job.state = { kind: "running", phase: "カバーを埋め込み中" };
  } else if (t.startsWith("[Metadata]")) {
    job.state = { kind: "running", phase: "曲情報を書き込み中" };
  } else if (t.startsWith("ERROR:")) {
    job.errorCount += 1; job.lastError = humanize(t.slice(6).trim());
  }
}

async function pump() {
  if (current || !toolsReady()) return;
  const job = [...jobs].reverse().find((j) => j.state.kind === "waiting");   // 先に追加したものから
  if (!job) return;
  current = job;
  job.state = { kind: "running", phase: "準備中" };
  renderJobs();
  try {
    await invoke("ensure_dir", { path: settings.folder });
    await invoke("start_download", { jobId: job.id, exe: tools.ytdlp, args: downloadArgs(job.url), cwd: settings.folder });
  } catch (e) {
    job.state = { kind: "failed", msg: String(e) };
    current = null;
    renderJobs();
    pump();
  }
}

function finishJob(job: Job, code: number | null, error: string | null) {
  favorites.markSaved(job.videoIDs);   // 途中で中止・失敗しても、できた曲ぶんは保存済みにする
  if (error === "中止" || job.state.kind === "cancelled") {
    job.state = { kind: "cancelled" };
  } else if (job.files.length === 0) {
    job.state = { kind: "failed", msg: job.lastError ?? (code === 0 ? "ファイルができませんでした" : `yt-dlp が終了コード ${code} で終わりました`) };
  } else {
    job.state = { kind: "done" };   // 一部が失敗していても、できた曲ぶんは完了
  }
  if (job.files.length) rn.open(settings.folder);   // 保存した曲を一覧に足す
  current = null;
  renderJobs();
  pump();
}

async function cancel(job: Job) {
  if (job === current) {
    job.state = { kind: "cancelled" };
    await invoke("cancel_download", { jobId: job.id });
  } else if (job.state.kind === "waiting") {
    job.state = { kind: "cancelled" };
    renderJobs();
  }
}
function retry(job: Job) {
  if (job.isActive) return;
  job.state = { kind: "waiting" }; job.progress = 0; job.files = []; job.videoIDs = []; job.log = []; job.errorCount = 0; job.lastError = undefined;
  renderJobs(); pump();
}
function remove(job: Job) {
  if (job.isActive) cancel(job);
  const i = jobs.indexOf(job);
  if (i >= 0) jobs.splice(i, 1);
  renderJobs();
}

/// 追加した直後に、題名・チャンネル名・サムネイルだけ先に取ってくる
async function prefetch(job: Job) {
  if (!tools.ytdlp) return;
  const args = [
    "--no-update", "--no-warnings", "--no-colors", "--encoding", "utf-8", "--flat-playlist", "--skip-download", "-I", "1",
    settings.wholePlaylist ? "--yes-playlist" : "--no-playlist",
    "--print", "%(playlist_title|)s\t%(title)s\t%(playlist_channel,playlist_uploader,channel,uploader|)s\t%(thumbnail|)s\t%(id|)s\t%(playlist_channel_id,channel_id|)s",
  ];
  if (tools.deno) args.push("--js-runtimes", `deno:${tools.deno}`);
  args.push("--", job.url);
  try {
    const r = await invoke<{ code: number | null; output: string }>("run_capture", { exe: tools.ytdlp, args, timeoutSec: 40 });
    if (r.code !== 0) return;
    const line = r.output.split(/\r?\n/).find((l) => l.includes("\t"));
    if (!line) return;
    const f = line.split("\t");
    if (f.length < 5) return;
    if (!jobs.includes(job)) return;
    if (job.playlistTitle == null && f[0]) job.playlistTitle = f[0];
    if (job.title == null) job.title = f[1];
    if (job.uploader == null && f[2] && f[2] !== "NA") job.uploader = f[2];
    if (!job.channelID && f[5]) job.channelID = f[5];
    if (!job.thumb) job.thumb = f[3] || (f[4] ? `https://i.ytimg.com/vi/${f[4]}/hqdefault.jpg` : undefined);
    renderJobs();
  } catch { /* 先読みは失敗しても困らない */ }
}

// ---------------------------------------------------------------- 画面（主）
const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const urlInput = $<HTMLInputElement>("urlInput");
const btnAdd = $<HTMLButtonElement>("btnAdd");
const jobsEl = $("jobs");

function updateAddButton() {
  const t = urlInput.value.trim();
  const isSearch = t !== "" && extractURLs(t).length === 0;
  btnAdd.disabled = t === "" || !toolsReady();
  btnAdd.textContent = isSearch ? "🔍 検索" : "＋ 追加";
  btnAdd.title = isSearch ? "YouTube を検索して、結果から選んで追加" : "URL を一覧に追加";
}

// ---------------------------------------------------------------- YouTube を検索（yt-dlp の ytsearch。Mac 版 Search.swift と同じ）
interface SearchResult { id: string; title: string; channel: string | null; duration: number | null; viewCount: number | null; channelID: string | null }
let sResults: SearchResult[] = [];
let sQuery = "";
let sCount = 20;
let sGeneration = 0;
let sBusy = false;
const srURL = (r: SearchResult) => `https://www.youtube.com/watch?v=${r.id}`;
function fmtDuration(s: number) {
  const p = (n: number) => String(n).padStart(2, "0");
  return s >= 3600 ? `${Math.floor(s / 3600)}:${p(Math.floor((s % 3600) / 60))}:${p(s % 60)}` : `${Math.floor(s / 60)}:${p(s % 60)}`;
}
function fmtViews(v: number) {
  if (v >= 1e8) return `${(v / 1e8).toFixed(1)}億回`;
  if (v >= 1e4) return `${(v / 1e4).toFixed(1)}万回`;
  return `${v}回`;
}
function openSearch(q: string) {
  $("searchPanel").hidden = false;
  const input = $<HTMLInputElement>("sInput");
  input.value = q;
  input.focus();
  runSearch(q, false);
}
async function runSearch(q: string, more: boolean) {
  if (!tools.ytdlp) return;
  q = q.trim();
  if (!q) return;
  if (more) sCount += 20; else { sCount = 20; sResults = []; }
  sQuery = q;
  sBusy = true;
  const gen = ++sGeneration;
  sRender(null);
  const args = [
    "--no-update", "--no-warnings", "--no-colors", "--encoding", "utf-8", "--flat-playlist", "--skip-download",
    "--print", "%(id)s\t%(title)s\t%(channel,uploader|)s\t%(duration|)s\t%(view_count|)s\t%(channel_id|)s",
  ];
  if (tools.deno) args.push("--js-runtimes", `deno:${tools.deno}`);
  args.push("--", `ytsearch${sCount}:${q}`);
  let error: string | null = null;
  try {
    const r = await invoke<{ code: number | null; output: string }>("run_capture", { exe: tools.ytdlp, args, timeoutSec: 60 });
    if (gen !== sGeneration) return;
    const found: SearchResult[] = [];
    for (const line of r.output.split(/\r?\n/)) {
      const f = line.split("\t");
      if (f.length < 5 || !f[0]) continue;
      found.push({
        id: f[0], title: f[1] || f[0], channel: f[2] && f[2] !== "NA" ? f[2] : null,
        duration: f[3] ? Number(f[3]) : null, viewCount: f[4] ? Number(f[4]) : null, channelID: f[5] || null,
      });
    }
    if (found.length) sResults = found;
    else error = r.code === 0 ? "見つかりませんでした" : humanize(r.output.split(/\r?\n/).filter(Boolean).pop() ?? "検索できませんでした");
  } catch (e) {
    if (gen !== sGeneration) return;
    error = String(e);
  }
  sBusy = false;
  sRender(error);
}
function sRender(error: string | null) {
  const list = $("sList");
  $("sStatus").textContent = sBusy ? `「${sQuery}」を YouTube で検索しています…` : (sResults.length ? `${sResults.length} 件` : "");
  if (sBusy && sResults.length === 0) { list.innerHTML = `<div class="empty"><div>検索しています…</div></div>`; return; }
  if (error && sResults.length === 0) { list.innerHTML = `<div class="empty"><div class="big">🔍</div><div>${esc(error)}</div></div>`; return; }
  const rows = sResults.map((r) => {
    const sub = [r.channel, [r.duration != null ? fmtDuration(r.duration) : "", r.viewCount != null ? fmtViews(r.viewCount) : ""].filter(Boolean).join(" ・ ")].filter(Boolean).join(" ・ ");
    const queued = jobs.some((j) => j.url === srURL(r));
    return `<div class="sr" data-id="${esc(r.id)}">
      <img class="thumb wide" src="https://i.ytimg.com/vi/${esc(r.id)}/mqdefault.jpg" alt="" loading="lazy" />
      <div class="body"><div class="title">${esc(r.title)}</div><div class="sub">${esc(sub)}</div></div>
      ${starButton(r.channelID)}
      ${queued ? `<span class="added">✓ 追加済み</span>` : `<button data-act="add" ${toolsReady() ? "" : "disabled"}>＋ 追加</button>`}
    </div>`;
  });
  rows.push(`<div class="more">${sBusy ? `<span class="note">検索しています…</span>` : `<button data-act="more">もっと見る</button>`}</div>`);
  list.innerHTML = rows.join("");
}
function bindSearch() {
  const input = $<HTMLInputElement>("sInput");
  input.addEventListener("keydown", (e) => { if (e.key === "Enter") runSearch(input.value, false); });
  $("sGo").addEventListener("click", () => runSearch(input.value, false));
  $("sClose").addEventListener("click", () => { $("searchPanel").hidden = true; });
  $("sList").addEventListener("click", (ev) => {
    const btn = (ev.target as HTMLElement).closest("button[data-act]") as HTMLButtonElement | null;
    if (!btn) return;
    if (btn.dataset.act === "more") { runSearch(sQuery, true); return; }
    const row = btn.closest(".sr") as HTMLElement | null;
    const r = sResults.find((x) => x.id === row?.dataset.id);
    if (!r) return;
    if (btn.dataset.act === "star") { favAdd(r.channelID!); return; }
    enqueue(srURL(r));
    const job = jobs.find((j) => j.url === srURL(r));
    if (job) { if (job.title == null) job.title = r.title; if (job.uploader == null && r.channel) job.uploader = r.channel; job.channelID ??= r.channelID ?? undefined; renderJobs(); }
    sRender(null);
  });
}

let renderQueued = false;
function renderJobs() {
  if (renderQueued) return;
  renderQueued = true;
  requestAnimationFrame(() => { renderQueued = false; renderJobsNow(); });
}
function renderJobsNow() {
  renderFavorites();
  if (jobs.length === 0) {
    jobsEl.innerHTML = `<div class="empty"><div class="big">♫</div><div>ここに保存した曲が並びます</div><div class="note">URL はこの窓にドラッグ＆ドロップしても追加できます</div></div>`;
    $("btnClear").hidden = true;
    return;
  }
  $("btnClear").hidden = !jobs.some((j) => !j.isActive);
  jobsEl.innerHTML = jobs.map((j) => {
    const thumb = j.thumb ? `<img class="thumb" src="${esc(j.thumb)}" alt="" />` : `<div class="thumb">${j.state.kind === "done" ? "♪" : "⤓"}</div>`;
    let sub2 = "";
    if (j.playlistTitle && j.title && j.state.kind === "running") sub2 = `<div class="sub">${esc(j.title)}</div>`;
    else if (j.uploader) sub2 = `<div class="sub">${esc(j.uploader)}</div>`;
    let status = "";
    if (j.state.kind === "running") {
      status = `<div class="prog"><progress max="1" value="${j.progress}"></progress><span class="sub">${esc(j.statusText)}</span></div>`;
    } else if (j.state.kind === "failed") {
      status = `<div class="sub err">${esc(j.statusText)}</div>`;
    } else if (j.state.kind === "done" && j.files.length > 0) {
      const f = j.files[0];
      const line = j.files.length > 1 ? `${j.files.length} 曲 → ${esc(basename(dirname(f)))}${SEP}` : esc(basename(f));
      status = `<div class="sub">${line}</div>` + (j.errorCount > 0 ? `<div class="sub warn">${j.errorCount} 曲は保存できませんでした（${esc(j.lastError ?? "")}）</div>` : "");
    } else {
      status = `<div class="sub">${esc(j.statusText)}</div>`;
    }
    const b: string[] = [];
    if (j.state.kind === "done") {
      b.push(`<button class="icon" data-act="reveal" title="エクスプローラで表示">🔍</button>`);
      b.push(`<button class="icon" data-act="play" title="再生（既定のアプリで開く）">▶</button>`);
    }
    if (j.state.kind === "failed" || j.state.kind === "cancelled" || (j.state.kind === "done" && j.errorCount > 0)) {
      b.push(`<button class="icon" data-act="retry" title="やり直す">↻</button>`);
    }
    b.push(starButton(j.channelID));
    b.push(`<button class="icon" data-act="log" title="yt-dlp の出力を見る" ${j.log.length ? "" : "disabled"}>≡</button>`);
    b.push(j.isActive
      ? `<button class="icon" data-act="cancel" title="中止">✕</button>`
      : `<button class="icon" data-act="remove" title="一覧から消す（ファイルは残ります）">🗑</button>`);
    return `<div class="job" data-id="${j.id}">${thumb}<div class="body"><div class="title" title="${esc(j.url)}">${esc(j.displayTitle)}</div>${sub2}${status}</div><div class="btns">${b.join("")}</div></div>`;
  }).join("");
}

jobsEl.addEventListener("click", async (ev) => {
  const btn = (ev.target as HTMLElement).closest<HTMLButtonElement>("button[data-act]");
  if (!btn) return;
  const row = btn.closest<HTMLElement>(".job")!;
  const job = jobs.find((j) => j.id === row.dataset.id);
  if (!job) return;
  switch (btn.dataset.act) {
    case "reveal": if (job.files[0]) await invoke("reveal", { path: job.files[0] }); else await openPath(settings.folder); break;
    case "play": if (job.files[0]) await openPath(job.files[0]); break;
    case "retry": retry(job); break;
    case "star": favAdd(job.channelID!); break;
    case "log": await message(job.log.slice(-60).join("\n"), { title: job.displayTitle }); break;
    case "cancel": await cancel(job); break;
    case "remove": remove(job); break;
  }
});

function renderFooter() {
  const el = $("toolStatus");
  if (installing) { el.innerHTML = `<span class="warn">⏳</span> ${esc(installMessage)}`; return; }
  if (toolsReady()) {
    const deno = tools.can_install && !tools.deno ? ` <span class="warn">・deno がありません（YouTube の解析に必要。設定から用意）</span>` : "";
    el.innerHTML = `<span class="ok">✔</span> yt-dlp ${esc(tools.version ?? "")} ・ ffmpeg${deno}`;
  } else {
    const names = [tools.ytdlp ? "" : "yt-dlp", tools.ffmpeg ? "" : "ffmpeg"].filter(Boolean).join(" と ");
    el.innerHTML = tools.can_install
      ? `<span class="warn">⚠</span> ${names} がありません <button id="btnInstallFooter">GitHub から用意する（約 200 MB）</button>`
      : `<span class="warn">⚠</span> ${names} が見つかりません。ターミナルで brew install yt-dlp ffmpeg を実行してください`;
    document.getElementById("btnInstallFooter")?.addEventListener("click", installTools);
  }
  updateAddButton();
}

function renderFolder() { const el = $("folderLabel"); el.textContent = abbreviate(settings.folder); el.title = settings.folder; }

async function chooseFolder() {
  const picked = await openDialog({ directory: true, defaultPath: settings.folder, title: "保存先" });
  if (typeof picked === "string") { settings.folder = picked; saveSettings(); renderFolder(); favScanFolders(); rn.open(settings.folder); }
}

// ---------------------------------------------------------------- 設定の画面
function renderToolDetail() {
  const el = $("toolDetail");
  const lines = [
    `yt-dlp: ${tools.ytdlp ?? "見つかりません"}${tools.version ? `（${tools.version}）` : ""}`,
    `ffmpeg: ${tools.ffmpeg ?? "見つかりません"}`,
    `deno: ${tools.deno ?? "見つかりません（YouTube の解析に必要）"}`,
  ];
  if (tools.can_install) lines.push(`用意した道具の置き場所: ${tools.tools_dir}`);
  el.innerHTML = lines.map(esc).join("<br>");
  $("btnInstall").hidden = !tools.can_install;
  ($("btnUpdate") as HTMLButtonElement).disabled = !tools.ytdlp;
}
function openSettings() {
  (document.querySelector(`input[name=coverMode][value=${settings.coverMode}]`) as HTMLInputElement).checked = true;
  $<HTMLInputElement>("optKeepThumb").checked = settings.keepThumbnail;
  $<HTMLInputElement>("optChannelFolders").checked = settings.channelFolders;
  $<HTMLInputElement>("optWholePlaylist").checked = settings.wholePlaylist;
  $<HTMLInputElement>("optIdInFilename").checked = settings.idInFilename;
  $<HTMLInputElement>("optAlbum").value = settings.albumName;
  $<HTMLInputElement>("optCheckFavorites").checked = settings.checkFavorites;
  $<HTMLInputElement>("optYtdlp").value = settings.ytdlpPath;
  $<HTMLInputElement>("optFfmpeg").value = settings.ffmpegPath;
  $("updateOut").hidden = true;
  renderToolDetail();
  $("settingsPanel").hidden = false;
}
function bindSettings() {
  document.querySelectorAll<HTMLInputElement>("input[name=coverMode]").forEach((r) =>
    r.addEventListener("change", () => { if (r.checked) { settings.coverMode = r.value as CoverMode; saveSettings(); } }));
  const bind = (id: string, key: keyof Settings) => $<HTMLInputElement>(id).addEventListener("change", (e) => {
    (settings as any)[key] = (e.target as HTMLInputElement).checked; saveSettings();
  });
  bind("optKeepThumb", "keepThumbnail"); bind("optChannelFolders", "channelFolders");
  bind("optWholePlaylist", "wholePlaylist"); bind("optIdInFilename", "idInFilename");
  bind("optCheckFavorites", "checkFavorites");
  $<HTMLInputElement>("optAlbum").addEventListener("change", (e) => { settings.albumName = (e.target as HTMLInputElement).value; saveSettings(); });
  $("btnAlbumDefault").addEventListener("click", () => { settings.albumName = DEFAULTS.albumName; $<HTMLInputElement>("optAlbum").value = settings.albumName; saveSettings(); });
  $<HTMLInputElement>("optYtdlp").addEventListener("change", (e) => { settings.ytdlpPath = (e.target as HTMLInputElement).value; saveSettings(); refreshTools(); });
  $<HTMLInputElement>("optFfmpeg").addEventListener("change", (e) => { settings.ffmpegPath = (e.target as HTMLInputElement).value; saveSettings(); refreshTools(); });
  $("btnRedetect").addEventListener("click", refreshTools);
  $("btnInstall").addEventListener("click", installTools);
  $("btnUpdate").addEventListener("click", async () => {
    if (!tools.ytdlp) return;
    const out = $("updateOut"); out.hidden = false; out.textContent = "更新中…";
    try {
      const r = await invoke<{ code: number | null; output: string }>("run_capture", { exe: tools.ytdlp, args: ["-U"], timeoutSec: 300 });
      out.textContent = r.output.trim() || (r.code === 0 ? "更新は不要でした（最新です）" : `終了コード ${r.code}`);
    } catch (e) { out.textContent = String(e); }
    refreshTools();
  });
  $("btnSettingsClose").addEventListener("click", () => { $("settingsPanel").hidden = true; });
}

// ---------------------------------------------------------------- ファイル名を整える（中身は rename.ts と cleaner.ts。Mac 版 RenameView / RuleViews と同じ）
const rn = new RenameModel({
  exists: (path) => invoke("path_exists", { path }),
  scan: (folder) => invoke("scan_library", { folder }),
  move: (pairs) => invoke("move_files", { pairs }),
  load: (name) => invoke("load_store", { name }),
  save: (name, json) => invoke("save_store", { name, json }),
  changed: () => rnRender(),
});
let rnOnlyChanged = false;
let rnShowRules = localStorage.getItem("showRenameRules") !== "0";
const chLabel = (c: string) => c === "" ? "（保存先の直下）" : c;
const input = (id: string) => $<HTMLInputElement>(id);
const button = (id: string) => $<HTMLButtonElement>(id);
const fmtDate = (t: number) => new Date(t).toLocaleString("ja-JP", { year: "numeric", month: "numeric", day: "numeric", hour: "numeric", minute: "2-digit" });

function rnRowHTML(i: RnItem): string {
  const c = isChanged(i);
  return `<div class="rn ${c ? "changed" : ""}" data-id="${i.id}">
    <div class="body">
      <div class="name"><input type="text" value="${esc(i.newBase)}" data-id="${i.id}" spellcheck="false" />${i.idSuffix ? `<span class="idtag" title="動画 ID${esc(i.idSuffix)} は隠してあります。更新のとき自動で付きます">[ID]</span>` : ""}<span class="ext">.${esc(i.ext)}</span></div>
      ${c ? `<div class="sub" title="${esc(i.originalBase)}">元: ${esc(i.originalBase)}</div>` : ""}
      ${i.error ? `<div class="sub err">${esc(i.error)}</div>` : ""}
    </div>
    ${c ? `<button class="icon" data-act="reset" title="この行を元に戻す">↶</button>` : ""}
    <button class="icon" data-act="reveal" title="エクスプローラで表示">🔍</button>
  </div>`;
}

function rnRender() {
  if ($("renamePanel").hidden) return;
  const sel = $<HTMLSelectElement>("rnScope");
  setHTML("rnScope", `<option value="">すべてのチャンネル</option>` + rn.channels.filter(Boolean).map((c) => `<option value="${esc(c)}">${esc(c)}</option>`).join(""));
  sel.value = rn.scope;
  $("renameFolder").textContent = rn.folder;

  // 一覧。書き直しても、入力中の欄のカーソルは残す
  const f = document.activeElement as HTMLInputElement | null;
  const focus = f?.closest("#rnList") && f.dataset.id ? { id: f.dataset.id, a: f.selectionStart, b: f.selectionEnd } : null;
  let html = "";
  if (rn.items.length === 0) {
    html = `<div class="empty">` + (!rn.ready ? `<div>曲を調べています…</div>`
      : `<div class="big">📁</div><div>${rn.folderMissing ? "保存先が見つかりません（ディスクはつながっていますか）" : "保存先に m4a / mp3 がありません"}</div>`) + `</div>`;
  } else {
    const groups = new Map<string, RnItem[]>();
    for (const i of rn.targets) if (!rnOnlyChanged || isChanged(i)) groups.set(i.channel, [...(groups.get(i.channel) ?? []), i]);
    for (const [ch, g] of groups) html += `<div class="ch">${ch === "" ? "📁" : "👤"} ${esc(chLabel(ch))} <span class="n">${g.length} 曲</span></div>` + g.map(rnRowHTML).join("");
    html ||= `<div class="empty">変更した曲はありません</div>`;
  }
  setHTML("rnList", html);
  if (focus && document.activeElement === document.body) {
    const el = document.querySelector<HTMLInputElement>(`#rnList input[data-id="${focus.id}"]`);
    el?.focus(); el?.setSelectionRange(focus.a, focus.b);
  }
  rnRenderRules();
  rnRenderStatus();
}

function rnRenderStatus() {
  const changed = rn.changedCount, errors = rn.errorCount, last = rn.lastBatch;
  $("rnHelp").textContent = rn.error || "置換も決まりも「新しい名前」に対してかかるので、何度でも重ねられます。「更新」を押すまでファイルは変わりません。末尾の動画 ID「 [xxxxxxxxxxx]」は隠してあり、更新のとき自動で付け直します。";
  $("rnHelp").classList.toggle("warn", !!rn.error);
  $("rnStatus").textContent = rn.folderMissing && rn.items.length ? "⚠ 保存先が見つかりません。前に読んだ一覧です" : rn.status || (rn.refreshing ? "フォルダの中身を確かめています…" : "");
  $("rnErrors").textContent = errors ? `⚠ ${errors} 件に問題` : "";
  $("rnResetErrors").hidden = errors === 0;
  $("rnCount").textContent = changed ? `${changed} 件を変更` : "変更なし";
  button("rnCommit").disabled = changed === 0 || errors > 0;
  button("rnResetAll").disabled = changed === 0;
  button("rnUndo").disabled = !rn.undoLabel;
  const garbled = rn.repairCount;
  button("rnRepair").hidden = garbled === 0;
  button("rnRepair").textContent = `化けそうな文字を直す（${garbled} 曲）`;
  button("rnTags").disabled = !rn.targets.length;
  button("rnUndo").title = `${rn.undoLabel ? `「${rn.undoLabel}」の前に戻す` : "置換や決まりをかける前に戻す"}（Ctrl+Alt+Z）`;
  button("rnUndoCommit").disabled = !last;
  button("rnUndoCommit").title = last ? `${fmtDate(last.date)} に書き換えた ${last.pairs.length} 件のファイル名を元に戻す` : "書き換えの記録はありません";
  $("rnSort").hidden = !rn.items.some((i) => i.channel === "");
  $("rnBusy").hidden = !rn.busy;
  $("rnBusy").textContent = rn.busy;
}

function rnRenderRules() {
  $("rnRules").hidden = !rnShowRules;
  button("rnToggleRules").textContent = rnShowRules ? "決まり ▸" : "決まり ◂";
  const inScope = (r: CleanRule) => !rn.scope || !r.channel || r.channel.normalize("NFC") === rn.scope.normalize("NFC");
  setHTML("rlList", rn.rules.map((r, n) => `<div class="rl ${inScope(r) ? "" : "off"}" data-n="${n}">
    <input type="checkbox" ${r.enabled ? "checked" : ""} />
    <div class="body" title="${esc(r.pattern)}"><div class="nm">${esc(r.name)}</div><div class="sub">${r.channel ? esc(r.channel) + " だけ" : esc(r.pattern)}</div></div>
    <div class="mv"><button data-act="up" title="上へ" ${n === 0 ? "disabled" : ""}>▲</button><button data-act="down" title="下へ" ${n === rn.rules.length - 1 ? "disabled" : ""}>▼</button></div>
    <button class="icon" data-act="edit" title="編集">✎</button>
    <button class="icon" data-act="run" title="この決まりだけ実行" ${inScope(r) && rn.items.length ? "" : "disabled"}>▶</button>
  </div>`).join(""));
  // チェックは HTML の文字が同じでも手で変わっているので、必ず合わせる
  document.querySelectorAll<HTMLInputElement>("#rlList input").forEach((el, n) => { el.checked = rn.rules[n].enabled; });
  button("rlRun").disabled = !rn.items.length || !rn.rules.some((r) => r.enabled);
  button("rlFind").disabled = !rn.items.length;
}

const rnReplaceArgs = (): [string, string, boolean, boolean] =>
  [input("rnSearch").value, input("rnReplace").value, input("rnRegex").checked, input("rnIgnoreCase").checked];

function bindRename() {
  const list = $("rnList");
  // 名前の編集: 入力中は文字だけ反映し、確定（change）で行を描き直す
  list.addEventListener("input", (ev) => {
    const inp = ev.target as HTMLInputElement;
    const item = rn.items.find((i) => i.id === inp.dataset.id);
    if (!item) return;
    item.newBase = inp.value;
    rn.validate();
    lastHTML.delete("rnList");       // 画面のほうが先に変わったので、次は必ず描き直す
    inp.closest(".rn")!.classList.toggle("changed", isChanged(item));
    rnRenderStatus();
  });
  // ボタンを押したために確定したときは、離すまで待つ（先に描き直すと、押したボタンが無くなってクリックが届かない）
  let pressing = false;
  document.addEventListener("pointerdown", () => { pressing = true; }, true);
  for (const t of ["pointerup", "pointercancel"]) document.addEventListener(t, () => { pressing = false; }, true);
  list.addEventListener("change", () => {
    if (pressing) document.addEventListener("pointerup", () => setTimeout(rnRender), { once: true }); else rnRender();
  });
  list.addEventListener("click", async (ev) => {
    const btn = (ev.target as HTMLElement).closest<HTMLButtonElement>("button[data-act]");
    const item = btn && rn.items.find((i) => i.id === btn.closest<HTMLElement>(".rn")!.dataset.id);
    if (!item) return;
    if (btn.dataset.act === "reset") { item.newBase = item.originalBase; rn.validate(); lastHTML.delete("rnList"); rnRender(); }
    if (btn.dataset.act === "reveal") await invoke("reveal", { path: item.path });
  });
  const replace = () => rn.replace(...rnReplaceArgs());
  $("rnApply").addEventListener("click", replace);
  for (const id of ["rnSearch", "rnReplace"]) $(id).addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.isComposing) replace(); });
  $("rnToRule").addEventListener("click", () => { if (input("rnSearch").value) openRule(rn.ruleFromSearch(...rnReplaceArgs())); });
  $("rnScope").addEventListener("change", (e) => { rn.scope = (e.target as HTMLSelectElement).value; rnRender(); $("rnList").scrollTop = 0; });
  $("rnOnlyChanged").addEventListener("change", () => { rnOnlyChanged = input("rnOnlyChanged").checked; rnRender(); });
  $("rnToggleRules").addEventListener("click", () => { rnShowRules = !rnShowRules; localStorage.setItem("showRenameRules", rnShowRules ? "1" : "0"); rnRender(); });
  $("rnUndo").addEventListener("click", () => rn.undoEdit());
  $("rnRepair").addEventListener("click", () => rn.repairNames());
  $("rnTags").addEventListener("click", () => openTags(rn.targets));
  $("rnResetAll").addEventListener("click", () => rn.resetAll());
  $("rnResetErrors").addEventListener("click", () => rn.resetErrors());
  $("rnRescan").addEventListener("click", () => rn.refresh());
  $("rnClose").addEventListener("click", () => { $("renamePanel").hidden = true; });
  $("rnSort").addEventListener("click", async () => { await sortIntoChannels(); await rn.refresh(); });
  const showFailed = async (failed: string[]) => {
    if (failed.length) await message(failed.slice(0, 8).join("\n") + (failed.length > 8 ? `\nほか ${failed.length - 8} 件` : ""), { title: `${failed.length} 件は名前を変えられませんでした`, kind: "warning" });
  };
  $("rnCommit").addEventListener("click", async () => {
    const n = rn.changedCount;
    if (!n || rn.errorCount) return;
    if (await ask(`${n} 件のファイル名を書き換えます。\n曲の中のタイトル（タグ）はそのままです。書き換えたあとでも「前回の更新を元に戻す」で戻せます。`, { title: "更新", okLabel: "更新", cancelLabel: "キャンセル" })) await showFailed(await rn.commit());
  });
  $("rnUndoCommit").addEventListener("click", async () => {
    const b = rn.lastBatch;
    if (!b) return;
    if (await ask(`${fmtDate(b.date)} に書き換えた ${b.pairs.length} 件を、元のファイル名に戻します。`, { title: "前回の更新を元に戻す", okLabel: "元に戻す", cancelLabel: "キャンセル" })) await showFailed(await rn.undoCommit());
  });

  // 整理の決まり
  $("rlList").addEventListener("change", (ev) => {
    const row = (ev.target as HTMLElement).closest<HTMLElement>(".rl")!;
    rn.rules[Number(row.dataset.n)].enabled = (ev.target as HTMLInputElement).checked;
    rn.saveRules(); rnRenderRules();
  });
  $("rlList").addEventListener("click", (ev) => {
    const act = (ev.target as HTMLElement).closest<HTMLButtonElement>("button[data-act]")?.dataset.act;
    if (!act) return;
    const n = Number((ev.target as HTMLElement).closest<HTMLElement>(".rl")!.dataset.n);
    if (act === "run") rn.run([rn.rules[n]]);
    if (act === "edit") openRule(rn.rules[n]);
    if (act === "up" || act === "down") {
      const to = act === "up" ? n - 1 : n + 1;
      [rn.rules[n], rn.rules[to]] = [rn.rules[to], rn.rules[n]];
      rn.saveRules(); rnRenderRules();
    }
  });
  $("rlList").addEventListener("dblclick", (ev) => {
    if ((ev.target as HTMLElement).closest(".body")) openRule(rn.rules[Number((ev.target as HTMLElement).closest<HTMLElement>(".rl")!.dataset.n)]);
  });
  $("rlTidy").addEventListener("change", () => { rn.tidyUp = input("rlTidy").checked; });
  $("rlRun").addEventListener("click", () => rn.runEnabled());
  $("rlNew").addEventListener("click", () => openRule(newRule({ channel: rn.scope, enabled: true })));
  $("rlDefaults").addEventListener("click", (e) => { e.preventDefault(); rn.restoreDefaults(); rnRenderRules(); });
  $("rlFind").addEventListener("click", openPhrases);
  bindRule();
  bindPhrases();
}
async function openRename() {
  $("renamePanel").hidden = false;
  rnRender();
  input("rnSearch").focus();
  await rn.open(settings.folder);
}

// 決まりを作る・直す
let reRule: CleanRule = newRule({});
function openRule(r: CleanRule) {
  reRule = r;
  input("reName").value = r.name; input("rePattern").value = r.pattern; input("reReplace").value = r.replacement;
  input("reIgnoreCase").checked = r.ignoreCase;
  const chs = rn.channels.filter(Boolean);
  if (r.channel && !chs.includes(r.channel)) chs.push(r.channel);
  const sel = $<HTMLSelectElement>("reChannel");
  sel.innerHTML = `<option value="">すべて</option>` + chs.map((c) => `<option value="${esc(c)}">${esc(c)}</option>`).join("");
  sel.value = r.channel;
  $("reDelete").hidden = !rn.rules.includes(r);
  $("rulePanel").hidden = false;
  input(r.pattern ? "reName" : "rePattern").focus();
  rePreview();
}
const reValue = (): CleanRule => ({
  ...reRule, name: input("reName").value.trim() || input("rePattern").value, pattern: input("rePattern").value.normalize("NFC"),
  replacement: input("reReplace").value, ignoreCase: input("reIgnoreCase").checked, channel: $<HTMLSelectElement>("reChannel").value,
});
function rePreview() {
  const r = reValue();
  let problem = "";
  if (r.pattern) try { if (compile(r.pattern, r.ignoreCase).test("")) problem = "何もないところにも当てはまる式です"; } catch { problem = "正規表現が読めません"; }
  const ok = !!r.pattern && !problem;
  button("reSave").disabled = !ok;
  button("reToSearch").disabled = !ok;
  const rows = ok ? rn.preview(r) : [];
  $("rePreview").innerHTML = problem ? `<span class="sub err">${problem}</span>`
    : rows.map(([a, b]) => `<div class="sub">${esc(a)}</div><div>→ ${esc(b)}</div>`).join("") || `<span class="sub">当てはまる曲はありません</span>`;
}
function bindRule() {
  const close = () => { $("rulePanel").hidden = true; };
  for (const id of ["rePattern", "reReplace"]) $(id).addEventListener("input", rePreview);
  for (const id of ["reIgnoreCase", "reChannel"]) $(id).addEventListener("change", rePreview);
  $("reCancel").addEventListener("click", close);
  $("reSave").addEventListener("click", () => {
    const n = rn.rules.indexOf(reRule), r = reValue();
    if (n >= 0) { rn.rules[n] = r; rn.saveRules(); } else rn.addOnTop([r]);
    close(); rnRenderRules();
  });
  $("reDelete").addEventListener("click", async () => {
    if (!(await ask(`決まり「${reRule.name}」を消しますか？`, { title: "整理の決まり", okLabel: "消す", cancelLabel: "キャンセル" }))) return;
    rn.rules = rn.rules.filter((r) => r !== reRule);
    rn.saveRules(); close(); rnRenderRules();
  });
  $("reToSearch").addEventListener("click", () => {
    const r = reValue();
    input("rnSearch").value = r.pattern; input("rnReplace").value = r.replacement;
    input("rnRegex").checked = true; input("rnIgnoreCase").checked = r.ignoreCase;
    close();
  });
}

// よく付いている語
let phItems: CommonPhrase[] = [];
let phPicked = new Set<number>();
function openPhrases() {
  phItems = rn.phrases();
  phPicked = new Set(phItems.flatMap((p, n) => (isLikely(p) ? [n] : [])));
  let ch: string | null = null;
  $("phList").innerHTML = phItems.map((p, n) => {
    const head = p.channel === ch ? "" : `<div class="ch">${esc(chLabel(p.channel))}</div>`;
    ch = p.channel;
    return `${head}<label class="ph"><input type="checkbox" data-n="${n}" ${phPicked.has(n) ? "checked" : ""} /><div class="body"><div>${esc(p.text)} <span class="note">${p.count} / ${p.total} 曲</span></div><div class="sub">例: ${esc(p.example)}</div></div></label>`;
  }).join("") || `<div class="empty">よく付いている語は見つかりませんでした</div>`;
  $("phrasePanel").hidden = false;
  $("phList").scrollTop = 0;
  phRenderButton();
}
function phRenderButton() { button("phApply").textContent = `${phPicked.size} 個の語を削除`; button("phApply").disabled = phPicked.size === 0; }
function bindPhrases() {
  $("phList").addEventListener("change", (ev) => {
    const el = ev.target as HTMLInputElement, n = Number(el.dataset.n);
    if (el.checked) phPicked.add(n); else phPicked.delete(n);
    phRenderButton();
  });
  $("phCancel").addEventListener("click", () => { $("phrasePanel").hidden = true; });
  $("phApply").addEventListener("click", () => {
    // 長い語から先に消す（短い語が長い語の一部のとき、残りかすを出さない）
    const rules = phItems.filter((_, n) => phPicked.has(n)).sort((a, b) => b.text.length - a.text.length).map(phraseRule);
    if (input("phKeep").checked) rn.addOnTop(rules);
    $("phrasePanel").hidden = true;
    rn.run(rules);
  });
}

// ---------------------------------------------------------------- 直下の曲をチャンネルに振り分ける（埋め込んだアーティスト名で）
function ytdlpFolderName(artist: string): string {
  const table: Record<string, string> = { "/": "⧸", "\\": "⧵", ":": "：", "|": "｜", "?": "？", "*": "＊", '"': "＂", "<": "＜", ">": "＞" };
  let s = [...artist].map((c) => table[c] ?? c).join("").trim();
  while (s.endsWith(".")) s = s.slice(0, -1);
  return s || "その他";
}
/// 曲のタグを ffprobe で読む（keys は「artist」「comment,purl」など）
async function readTags(path: string, keys: string): Promise<Record<string, string>> {
  const ffprobe = dirname(tools.ffmpeg!) + SEP + basename(tools.ffmpeg!).replace(/^ffmpeg/, "ffprobe");
  try {
    const r = await invoke<{ code: number | null; output: string }>("run_capture", {
      exe: ffprobe, args: ["-v", "quiet", "-print_format", "json", "-show_entries", `format_tags=${keys}`, path], timeoutSec: 30,
    });
    const tags = JSON.parse(r.output).format?.tags ?? {};
    return Object.fromEntries(Object.entries(tags).map(([k, v]) => [k.toLowerCase(), String(v)]));
  } catch { return {}; /* 読めなければ無し */ }
}
async function readArtist(path: string): Promise<string | null> {
  const a = (await readTags(path, "artist")).artist;
  return a?.trim() ? a : null;
}
async function sortIntoChannels() {
  if (!tools.ffmpeg) { await message("ffmpeg（ffprobe）が必要です。", { kind: "warning" }); return; }
  const files = (await invoke<LibFile[]>("scan_library", { folder: settings.folder })).filter((f) => f.channel === "");
  if (files.length === 0) { await message("保存先の直下に曲はありません。すでにチャンネルごとのフォルダに入っています。"); return; }
  const ok = await ask(`直下の ${files.length} 曲をチャンネルのフォルダに振り分けます。\n曲に埋め込んであるチャンネル名（アーティスト）のフォルダへ移します。入っていない曲はそのまま残します。`, { title: "振り分け", okLabel: "振り分ける", cancelLabel: "キャンセル" });
  if (!ok) return;
  const pairs: { from: string; to: string }[] = [];
  const noArtist: string[] = [];
  for (const f of files) {
    const a = await readArtist(f.path);
    if (!a) { noArtist.push(basename(f.path)); continue; }
    pairs.push({ from: f.path, to: settings.folder + SEP + ytdlpFolderName(a) + SEP + basename(f.path) });
  }
  const results = pairs.length ? await invoke<{ from: string; ok: boolean; error: string | null }[]>("move_files", { pairs }) : [];
  const moved = results.filter((r) => r.ok).length;
  const channels = new Set(pairs.filter((p) => results.find((r) => r.from === p.from)?.ok).map((p) => basename(dirname(p.to))));
  const exists = results.filter((r) => !r.ok && r.error?.includes("同じ名前")).length;
  const failed = results.filter((r) => !r.ok && !r.error?.includes("同じ名前")).length;
  const lines = [moved ? `${moved} 曲を ${channels.size} 個のチャンネルフォルダに振り分けました` : "振り分けた曲はありません"];
  if (noArtist.length) lines.push(`チャンネル名が入っていないので残した: ${noArtist.length} 曲`);
  if (exists) lines.push(`同じ名前のファイルが先にあるので残した: ${exists} 曲`);
  if (failed) lines.push(`移せなかった: ${failed} 曲`);
  await message(lines.join("\n"), { title: "振り分け" });
}

// ---------------------------------------------------------------- お気に入りチャンネル（判定と取得は favorites.ts。Mac 版 FavoritesView と同じ）
const favorites = new Favorites({
  async ytdlp(args) {
    if (!tools.ytdlp) throw new Error("yt-dlp がありません（設定で用意してください）");
    const a = ["--no-update", "--no-warnings", "--no-colors", "--encoding", "utf-8", "--flat-playlist", "--skip-download"];
    if (tools.deno) a.push("--js-runtimes", `deno:${tools.deno}`);
    return invoke<{ code: number | null; output: string }>("run_capture", { exe: tools.ytdlp, args: [...a, ...args], timeoutSec: 60 });
  },
  folderVideoIDs,
  folderName: (c) => ytdlpFolderName(c).normalize("NFC"),
  humanize,
  load: () => invoke<string | null>("load_favorites"),
  save: (json) => invoke("save_favorites", { json }),
  changed: () => { renderJobs(); if (!$("searchPanel").hidden) sRender(null); },   // ☆ の色も変わる
});
let fvFolders: string[] = [];    // 保存先にあるチャンネル名のフォルダ
let fvSelected: string | null = null;   // 選んでいるチャンネル。null なら「すべての新着」

/// フォルダの中の曲の動画 ID。ファイル名の末尾の [動画ID]、無ければ曲に埋め込んだ URL（コメント）から
async function folderVideoIDs(folder: string): Promise<string[]> {
  const files = (await invoke<LibFile[]>("scan_library", { folder: settings.folder })).filter((f) => f.channel.normalize("NFC") === folder);
  files.sort((a, b) => a.name.localeCompare(b.name, "ja"));
  const ids: (string | null)[] = files.map((f) => videoIDOf(f.name));
  const rest = files.map((_, i) => i).filter((i) => !ids[i]);
  // ffprobe は 1 曲ずつしか読めないので、4 つずつ並べて動かす
  if (tools.ffmpeg) await Promise.all([0, 1, 2, 3].map(async () => {
    for (let i = rest.shift(); i !== undefined; i = rest.shift()) ids[i] = await embeddedID(files[i].path);
  }));
  return ids.filter((x) => x != null);
}
async function embeddedID(path: string): Promise<string | null> {
  // 説明文にはほかの動画の URL も書かれているので、値の全体が URL のものだけを見る
  for (const v of Object.values(await readTags(path, "comment,purl"))) {
    const m = v.trim().match(/^https?:\/\/(?:www\.youtube\.com\/watch\?v=|youtu\.be\/)([A-Za-z0-9_-]{11})\S*$/);
    if (m) return m[1];
  }
  return null;
}
async function favScanFolders() {
  const files = await invoke<LibFile[]>("scan_library", { folder: settings.folder });
  // 「その他」はチャンネル名が取れなかった曲の置き場
  fvFolders = [...new Set(files.map((f) => f.channel.normalize("NFC")))].filter((c) => c && c !== "その他").sort((a, b) => a.localeCompare(b, "ja"));
  renderFavorites();
}

const activeJob = (v: ChannelVideo) => jobs.find((j) => j.isActive && j.url === videoURL(v.id));
/// 新着のうち、まだ保存の一覧に入れていないもの（共同投稿で 2 つのチャンネルに出る動画は 1 回だけ）
function favNew(id: string | null = null): { channel: FavoriteChannel; video: ChannelVideo }[] {
  const active = new Set(jobs.filter((j) => j.isActive).map((j) => j.url));
  const seen = new Set<string>();
  return favorites.channels.filter((c) => !id || c.id === id)
    .flatMap((channel) => favorites.newVideos(channel).map((video) => ({ channel, video })))
    .filter(({ video }) => !active.has(videoURL(video.id)) && !seen.has(video.id) && !!seen.add(video.id));
}
function favSave(v: ChannelVideo, c: FavoriteChannel) {
  if (activeJob(v)) return;
  // 前に失敗・中止した行が残っていれば、二重に並べずその行をやり直す
  const old = jobs.find((j) => j.url === videoURL(v.id) && j.state.kind !== "done");
  if (old) { retry(old); return; }
  enqueue(videoURL(v.id));
  const job = jobs.find((j) => j.url === videoURL(v.id))!;
  job.title ??= v.title; job.uploader ??= c.name; job.channelID ??= c.id;
}
async function favAdd(input: string) {
  if (!tools.ytdlp) return null;
  return favorites.add(input);
}
function starButton(id: string | null | undefined): string {
  if (!id) return "";
  const on = favorites.has(id);
  return `<button class="icon star ${on ? "on" : ""}" data-act="star" ${on || favorites.adding != null || !tools.ytdlp ? "disabled" : ""} title="${on ? "お気に入りに登録済みのチャンネル" : "このチャンネルをお気に入りに登録"}">${on ? "★" : "☆"}</button>`;
}

/// 変わったときだけ書き換える（保存の進み具合のたびに画像がちらつかないように）
const lastHTML = new Map<string, string>();
function setHTML(id: string, html: string) {
  if (lastHTML.get(id) === html) return;
  lastHTML.set(id, html);
  $(id).innerHTML = html;
}
function renderFavorites() {
  const total = favNew().length;
  $("btnFav").textContent = total ? `★ お気に入り（新着 ${total}）` : "☆ お気に入り";
  if ($("favPanel").hidden) return;
  const sel = favorites.channels.find((c) => c.id === fvSelected) ?? null;
  const cnt = (n: number) => (n ? `<span class="cnt">${n}</span>` : "");
  const folders = favorites.unregistered(fvFolders);
  const busy = favorites.adding != null || !tools.ytdlp ? "disabled" : "";

  // 上: 登録
  $<HTMLButtonElement>("fvAdd").disabled = !!busy;
  const note = $("fvNote");
  note.style.color = favorites.adding == null && favorites.addError ? "var(--red)" : "";
  note.textContent = favorites.adding != null ? `⏳ ${favorites.adding} を調べて登録しています…`
    : favorites.addError ?? "保存先に曲があるチャンネルは、保存済みの最新の曲より後に出た動画が「新着」になります。曲がなければ、登録したあとに出た動画が新着です。";

  // 左: チャンネル
  setHTML("fvSide",
    `<button class="chan ${sel ? "" : "on"}" data-ch=""><span class="nm">✦ すべての新着</span>${cnt(total)}</button>`
    + (favorites.channels.length ? `<h4>お気に入り</h4>` : "")
    + favorites.channels.map((c) => `<button class="chan ${c === sel ? "on" : ""}" data-ch="${esc(c.id)}"><span class="nm" title="${esc(c.name)}">${esc(c.name)}</span>${favorites.errors.has(c.id) ? "⚠" : ""}${cnt(favNew(c.id).length)}</button>`).join("")
    + (folders.length ? `<h4>保存先のチャンネル（未登録）</h4>`
      + folders.map((f) => `<div class="fold"><span class="nm" title="${esc(f)}">${esc(f)}</span><button class="icon star" data-folder="${esc(f)}" ${busy} title="お気に入りに登録">☆</button></div>`).join("")
      + `<div class="fold"><button data-allfolders="1" ${busy}>すべて登録</button></div>` : ""));

  // 右: 動画
  $("fvHead").hidden = !sel;
  if (sel) {
    const err = favorites.errors.get(sel.id);
    const other = sel.folder && sel.folder !== ytdlpFolderName(sel.name).normalize("NFC") ? `　（保存先のフォルダ: ${sel.folder}）` : "";
    const sub = err ? `確認できませんでした: ${err}` : `最後の確認: ${sel.lastChecked ? new Date(sel.lastChecked).toLocaleString("ja-JP", { dateStyle: "short", timeStyle: "short" }) : "—"}${other}`;
    setHTML("fvHead", `<div class="body"><div class="title">${esc(sel.name)}</div><div class="sub ${err ? "warn" : ""}">${esc(sub)}</div></div>
      <button data-act="open">YouTube で開く</button><button data-act="drop" title="お気に入りから外す（保存した曲は残ります）">外す…</button>`);
  }
  const rows = sel ? sel.latest.map((video) => ({ channel: sel, video }))
    : favorites.channels.flatMap((channel) => favorites.newVideos(channel).map((video) => ({ channel, video })));
  setHTML("fvList", rows.length ? rows.map(({ channel, video: v }) => {
    const isNew = channel.pending.includes(v.id);
    const d = v.date?.length === 8 ? `${v.date.slice(0, 4)}/${v.date.slice(4, 6)}/${v.date.slice(6)} ごろ` : "";
    const sub = [sel ? "" : channel.name, d, v.duration != null ? fmtDuration(v.duration) : "", v.viewCount != null ? fmtViews(v.viewCount) : ""].filter(Boolean).join(" ・ ");
    const job = activeJob(v);
    const blocked = blockedReason(v);
    const right = job ? `<span class="added">${esc(job.statusText)}</span>`
      : favorites.saved.has(v.id) ? `<span class="added">✓ 保存済み</span>`
      : blocked ? `<span class="added">${blocked}</span>`
      : (isNew ? `<button class="icon" style="font-size:12px" data-act="skip" title="保存しないで新着から外す">見送る</button>` : "") + `<button data-act="save" ${toolsReady() ? "" : "disabled"}>⤓ 保存</button>`;
    return `<div class="sr" data-id="${esc(v.id)}" data-ch="${esc(channel.id)}">
      <img class="thumb wide" src="https://i.ytimg.com/vi/${esc(v.id)}/mqdefault.jpg" alt="" loading="lazy" />
      <div class="body"><div class="title">${isNew ? `<span class="badge">新着</span>` : ""}${esc(v.title)}</div><div class="sub">${esc(sub)}</div></div>${right}</div>`;
  }).join("") : favorites.channels.length === 0
    ? `<div class="empty"><div class="big">☆</div><div>よく聴くチャンネルを登録すると、新着だけをまとめて保存できます</div><div class="note">検索結果や保存した曲の ☆ を押しても登録できます</div></div>`
    : `<div class="empty"><div class="big">✓</div><div>${sel ? "動画がありません" : "新着はありません"}</div></div>`);

  // 下
  const n = favNew(sel?.id ?? null).length;
  $<HTMLButtonElement>("fvCheck").disabled = favorites.checking != null || favorites.channels.length === 0 || !tools.ytdlp;
  $("fvStatus").textContent = favorites.checking != null ? `${favorites.checking} を確認しています…` : "";
  $("fvSkipAll").hidden = n === 0;
  $<HTMLButtonElement>("fvSaveAll").disabled = n === 0 || !toolsReady();
  $("fvSaveAll").textContent = n ? `⤓ 新着 ${n} 本を保存` : "新着を保存";
}
function openFavorites() {
  $("favPanel").hidden = false;
  renderFavorites();
  favScanFolders();
}
function bindFavorites() {
  const input = $<HTMLInputElement>("fvInput");
  const register = async () => {
    if (!input.value.trim()) return;
    const id = await favAdd(input.value);
    if (id) { input.value = ""; fvSelected = id; $("fvList").scrollTop = 0; renderFavorites(); }
  };
  input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.isComposing) register(); });
  $("fvAdd").addEventListener("click", register);
  $("btnFav").addEventListener("click", openFavorites);
  $("fvClose").addEventListener("click", () => { $("favPanel").hidden = true; });
  $("fvCheck").addEventListener("click", () => favorites.check());
  $("fvSkipAll").addEventListener("click", () => favorites.skip(favNew(fvSelected).map((n) => n.video.id)));
  // 古いものから順に入れる（一覧では新しいものが上になる）
  $("fvSaveAll").addEventListener("click", () => favNew(fvSelected).reverse().forEach((n) => favSave(n.video, n.channel)));
  $("fvSide").addEventListener("click", (ev) => {
    const b = (ev.target as HTMLElement).closest<HTMLButtonElement>("button");
    if (!b) return;
    if (b.dataset.folder) favorites.addFolders([b.dataset.folder]);
    else if (b.dataset.allfolders) favorites.addFolders(favorites.unregistered(fvFolders));
    else { fvSelected = b.dataset.ch || null; $("fvList").scrollTop = 0; renderFavorites(); }
  });
  $("fvHead").addEventListener("click", async (ev) => {
    const act = (ev.target as HTMLElement).closest<HTMLButtonElement>("button")?.dataset.act;
    const c = favorites.channels.find((x) => x.id === fvSelected);
    if (!act || !c) return;
    if (act === "open") { await openUrl(channelURL(c.id)); return; }
    if (await ask(`「${c.name}」をお気に入りから外しますか？\n保存した曲はそのまま残ります。`, { title: "お気に入り", okLabel: "外す", cancelLabel: "キャンセル" })) {
      fvSelected = null;
      favorites.remove(c.id);
    }
  });
  $("fvList").addEventListener("click", (ev) => {
    const b = (ev.target as HTMLElement).closest<HTMLButtonElement>("button[data-act]");
    const row = b?.closest<HTMLElement>(".sr");
    const c = favorites.channels.find((x) => x.id === row?.dataset.ch);
    const v = c?.latest.find((x) => x.id === row?.dataset.id);
    if (!b || !c || !v) return;
    if (b.dataset.act === "skip") favorites.skip([v.id]); else favSave(v, c);
  });
}

// ---------------------------------------------------------------- 起動
async function main() {
  if (!settings.folder) { settings.folder = await invoke<string>("default_folder"); saveSettings(); }
  const override = await invoke<string | null>("folder_override");   // 動作確認用（保存はしない）
  if (override) settings.folder = override;
  renderFolder();
  document.querySelectorAll<HTMLButtonElement>("#formatSeg button").forEach((b) => {
    b.classList.toggle("on", b.dataset.format === settings.format);
    b.addEventListener("click", () => {
      settings.format = b.dataset.format as Format; saveSettings();
      document.querySelectorAll("#formatSeg button").forEach((x) => x.classList.toggle("on", x === b));
    });
  });
  urlInput.addEventListener("input", updateAddButton);
  urlInput.addEventListener("keydown", (e) => { if (e.key === "Enter") addFromText(); });
  btnAdd.addEventListener("click", addFromText);
  $("btnClip").addEventListener("click", addFromClipboard);
  $("btnFolder").addEventListener("click", chooseFolder);
  $("btnOpenFolder").addEventListener("click", async () => { await invoke("ensure_dir", { path: settings.folder }); await openPath(settings.folder); });
  $("btnSettings").addEventListener("click", openSettings);
  $("btnRename").addEventListener("click", openRename);
  $("btnUsb").addEventListener("click", () => openUsb());
  $("btnClear").addEventListener("click", () => { for (let i = jobs.length - 1; i >= 0; i--) if (!jobs[i].isActive) jobs.splice(i, 1); renderJobs(); });
  document.addEventListener("keydown", (e) => {
    const mod = e.ctrlKey || e.metaKey;   // Windows は Ctrl、Mac で動かすときは ⌘
    if (mod && e.shiftKey && e.key.toLowerCase() === "v") { e.preventDefault(); addFromClipboard(); }
    if (mod && e.shiftKey && e.key.toLowerCase() === "o") { e.preventDefault(); openPath(settings.folder); }
    if (mod && e.shiftKey && e.key.toLowerCase() === "f") { e.preventDefault(); openFavorites(); }
    if (mod && e.shiftKey && e.key.toLowerCase() === "u") { e.preventDefault(); openUsb(); }
    if (mod && !e.shiftKey && e.key.toLowerCase() === "r") { e.preventDefault(); openRename(); }
    if (mod && e.altKey && e.code === "KeyZ" && !$("renamePanel").hidden) { e.preventDefault(); rn.undoEdit(); }
    if (e.key === "Escape" && !e.isComposing) {
      // 上に重なっている窓から 1 つずつ閉じる
      if (!$("tagPanel").hidden) { closeTags(); return; }
      const top = ["rulePanel", "phrasePanel", "usbPanel"].find((id) => !$(id).hidden);
      if (top) { $(top).hidden = true; return; }
      $("settingsPanel").hidden = true; $("renamePanel").hidden = true; $("searchPanel").hidden = true; $("favPanel").hidden = true;
    }
  });
  // URL のドラッグ＆ドロップ
  document.addEventListener("dragover", (e) => e.preventDefault());
  document.addEventListener("drop", (e) => { e.preventDefault(); const t = e.dataTransfer?.getData("text") ?? ""; extractURLs(t).forEach(enqueue); });
  bindSettings();
  bindRename();
  bindSearch();
  bindFavorites();
  bindUsbAndTags({ folder: () => settings.folder, ffmpeg: () => tools.ffmpeg });
  // USB への書き込みやタグの書き換えの途中で窓を閉じようとしたら、確かめる
  await getCurrentWindow().onCloseRequested(async (e) => {
    if (isWorking() && !await ask("USB メモリやタグの作業の途中です。中止して終了しますか？", { title: "終了", kind: "warning", okLabel: "中止して終了", cancelLabel: "キャンセル" })) e.preventDefault();
  });
  await favorites.load();

  await listen<{ job_id: string; line: string }>("dl-line", (ev) => {
    const job = jobs.find((j) => j.id === ev.payload.job_id);
    if (job) { applyLine(job, ev.payload.line); renderJobs(); }
  });
  await listen<{ job_id: string; code: number | null; error: string | null }>("dl-done", (ev) => {
    const job = jobs.find((j) => j.id === ev.payload.job_id);
    if (job) finishJob(job, ev.payload.code, ev.payload.error);
    else { current = null; pump(); }
  });
  await listen<{ message: string }>("tools-progress", (ev) => { installMessage = ev.payload.message; renderFooter(); });

  renderJobs();
  await refreshTools();
  urlInput.focus();
  const q = await invoke<string | null>("search_override");   // 動作確認用
  if (q) openSearch(q);
  if (await invoke<string | null>("favorites_override")) openFavorites();   // 動作確認用
  if (settings.checkFavorites && tools.ytdlp) favorites.check();
  await rn.open(settings.folder);   // 曲の一覧を先に読んでおく（窓を開いたときにすぐ出せるように）
  const r = await invoke<string | null>("rename_override");   // 動作確認用
  if (r) await openRename();
  if (r === "rules") rn.runEnabled();
  if (r === "phrases") openPhrases();
  const u = await invoke<string | null>("usb_override");   // 動作確認用
  if (u === "tags") { await openRename(); await openTags(rn.targets); } else if (u) await openUsb(u === "clean" ? "clean" : "copy");
}
main();
