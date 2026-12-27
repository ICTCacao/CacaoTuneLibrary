// 「USB にコピー」と「タグを整える」の画面（Mac 版 UsbView.swift / TagView.swift にあたる）
import { invoke } from "@tauri-apps/api/core";
import { ask, message } from "@tauri-apps/plugin-dialog";
import { bytes, relOf, UsbModel, type Mode, type UsbFile, type UsbSong } from "./usb.ts";
import { composeMeta, forLibrary, parseMeta, tagLabel, type Change } from "./tags.ts";
import type { RnItem } from "./rename.ts";

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const input = (id: string) => $<HTMLInputElement>(id);
const button = (id: string) => $<HTMLButtonElement>(id);
const esc = (s: string) => s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c] as string));
const chLabel = (c: string) => c || "（直下）";
const showFailures = (f: string[]) => message(f.slice(0, 8).join("\n") + (f.length > 8 ? `\nほか ${f.length - 8} 件` : ""), { title: `${f.length} 件の失敗`, kind: "warning" });

interface Context { folder(): string; ffmpeg(): string | null }
let ctx: Context;

// ---------------------------------------------------------------- USB にコピー
export const usb: UsbModel = new UsbModel({
  volumes: () => invoke("usb_volumes"),
  songs: (folder) => invoke("usb_songs", { folder }),
  list: (root) => invoke("usb_list", { root }),
  meta: (path) => invoke("song_meta", { ffmpegPath: ctx.ffmpeg(), path }),
  copy: (a) => invoke("usb_copy", { ffmpegPath: ctx.ffmpeg(), ...a }),
  cleanParts: (root, dirs) => invoke("usb_clean_parts", { root, dirs }),
  remove: (root, rels) => invoke("usb_delete", { root, rels, library: usb.folder }),
  loadUnpicked: async () => JSON.parse((await invoke<string | null>("load_store", { name: "usb-unpicked" })) ?? "[]"),
  saveUnpicked: (keys) => invoke("save_store", { name: "usb-unpicked", json: JSON.stringify(keys) }),
  hasFfmpeg: () => !!ctx.ffmpeg(),
  changed: () => renderSoon(),
});
let tab: "copy" | "clean" = "copy";
let mode: Mode = localStorage.getItem("usbMode") === "addNew" ? "addNew" : "replaceAll";
let queued = false;
function renderSoon() {
  if (queued) return;
  queued = true;
  setTimeout(() => { queued = false; render(); }, usb.working ? 250 : 0);
}

function shownSongs(): UsbSong[] {
  const q = input("usSearch").value.trim().toLowerCase(), show = $<HTMLSelectElement>("usShow").value;
  return usb.songs.filter((s) => (!q || `${s.base}\n${s.channel}`.toLowerCase().includes(q)) && (
    show === "picked" ? s.picked : show === "unpicked" ? !s.picked : show === "missing" ? s.state !== "same" && s.state !== "done"
    : show === "fixes" ? s.fixes.length > 0 : show === "remaining" ? s.remaining.length > 0 : true));
}
function shownFiles(): UsbFile[] {
  const q = input("usSearch").value.trim().toLowerCase(), only = input("usOnlyExtra").checked;
  return usb.files.filter((f) => (!only || !f.inLibrary) && (!q || f.rel.normalize("NFC").toLowerCase().includes(q)));
}
function groups<T>(list: T[], by: (x: T) => string): [string, T[]][] {
  const m = new Map<string, T[]>();
  for (const x of list) { const k = by(x); const g = m.get(k); if (g) g.push(x); else m.set(k, [x]); }
  return [...m];
}

const STATE: Record<string, string> = { update: "USB のほうが古い", same: "✓ USB にあり", clash: "USB で同じ名前になる曲がある", copying: "コピー中…", done: "✓ コピーしました", failed: "失敗" };
let last = "";
function render() {
  if ($("usbPanel").hidden) return;
  const copy = tab === "copy", dis = usb.busy ? "disabled" : "";
  document.querySelectorAll<HTMLButtonElement>("#usTab button").forEach((b) => { b.classList.toggle("on", b.dataset.tab === tab); b.disabled = !!usb.working; });
  const v = usb.volume, sel = $<HTMLSelectElement>("usVolume");
  sel.innerHTML = (v ? "" : `<option value="">${usb.volumes.length ? "選んでください" : "見つかりません"}</option>`)
    + usb.volumes.map((x) => `<option value="${esc(x.root)}">${esc(x.name)}・${esc(x.format)}</option>`).join("");
  sel.value = usb.root;
  sel.disabled = usb.busy;
  $("usInfo").textContent = v ? `${usb.files.length} 曲・空き ${bytes(v.free)}` : "";
  document.querySelectorAll<HTMLElement>("#usbPanel [data-for]").forEach((e) => { e.hidden = e.dataset.for !== tab; });
  document.querySelectorAll<HTMLInputElement>("#usTools input, #usTools button, #usTools select").forEach((e) => { e.disabled = !!usb.working; });
  $("usExtraN").textContent = String(usb.onlyOnUsb);
  $("usHelp").textContent = copy
    ? "化けそうな文字（分かれた濁点・⧸・絵文字・飾り文字）は、USB に入れる曲のファイル名とタグで直します。PC の保存先の曲は変わりません。外した曲は次も外れたままです。"
    : "消すのは USB の曲（m4a / mp3）と、空になったフォルダだけです。PC の保存先の曲は消えません。";

  let html = "";
  if (copy) {
    for (const [ch, list] of groups(shownSongs(), (s) => s.channel)) {
      const n = list.filter((s) => s.picked).length;
      html += `<div class="ch"><input type="checkbox" data-ch="${esc(ch)}" ${n === list.length ? "checked" : ""} ${n && n < list.length ? "data-mixed" : ""} ${dis} />${esc(chLabel(ch))} <span class="n">${n} / ${list.length} 曲</span></div>`
        + list.map((s) => `<label class="us ${s.picked ? "" : "off"}" title="USB での名前: ${esc(relOf(s))}"><input type="checkbox" data-id="${esc(s.id)}" ${s.picked ? "checked" : ""} ${dis} />
          <span class="body"><span class="nm">${esc(s.base)}</span>${s.fixes.length ? `<span class="sub ${s.remaining.length ? "warn" : ""}">直す文字: ${esc(s.fixes.join("、"))}</span>` : ""}${s.error ? `<span class="sub err">${esc(s.error)}</span>` : ""}</span>
          <span class="st ${s.state}">${STATE[s.state] ?? ""}</span><span class="n">${bytes(s.size)}</span></label>`).join("");
    }
  } else {
    for (const [d, list] of groups(shownFiles(), (f) => f.dir)) {
      const n = list.filter((f) => f.checked).length;
      html += `<div class="ch"><input type="checkbox" data-dir="${esc(d)}" ${n === list.length ? "checked" : ""} ${n && n < list.length ? "data-mixed" : ""} ${dis} />${esc(chLabel(d))} <span class="n">${list.length} 曲</span></div>`
        + list.map((f) => `<label class="us"><input type="checkbox" data-rel="${esc(f.rel)}" ${f.checked ? "checked" : ""} ${dis} /><span class="body"><span class="nm">${esc(f.name)}</span></span>
          <span class="st update">${f.inLibrary ? "" : "USB にだけある"}</span><span class="n">${bytes(f.size)}</span></label>`).join("");
    }
  }
  html ||= `<div class="empty"><div class="big">🚗</div><div>${esc(usb.scanning ? "調べています…" : usb.error || (!copy && !v ? "USB メモリをつないでください" : !copy && !usb.files.length ? "USB に曲はありません" : "当てはまる曲がありません"))}</div></div>`;
  if (html !== last) { $("usList").innerHTML = html; last = html; }
  document.querySelectorAll<HTMLInputElement>("#usList input").forEach((e) => { e.indeterminate = e.dataset.mixed !== undefined; });

  // 下
  const p = usb.progress, prog = $<HTMLProgressElement>("usProgress");
  prog.hidden = !usb.working; prog.max = Math.max(p.total, 1); prog.value = p.done;
  $("usStatus").textContent = usb.working ? `${usb.working} ${p.done} / ${p.total}` : usb.scanning ? "調べています…" : usb.result;
  $("usStatus").classList.toggle("warn", !usb.working && usb.failures.length > 0);
  button("usFailures").hidden = !!usb.working || !usb.failures.length;
  button("usRescan").disabled = usb.busy;
  button("usStop").hidden = !usb.working;
  const jobs = usb.jobs(mode), picked = usb.files.filter((f) => f.checked), why = usb.scanning ? "" : usb.problem(mode);
  $("usTotal").textContent = copy ? `コピーするのは ${jobs.length} 曲・${bytes(jobs.reduce((a, s) => a + s.size, 0))}` : `選択 ${picked.length} 曲・${bytes(picked.reduce((a, f) => a + f.size, 0))}`;
  $("usWhy").textContent = copy && !usb.working ? why : "";
  button("usStart").textContent = mode === "replaceAll" && usb.files.length ? "消して入れ直す…" : "コピーする";
  button("usStart").disabled = usb.busy || !!why;
  button("usDelete").disabled = usb.busy || !picked.length;
  button("usDeleteAll").disabled = usb.busy || !usb.files.length;
}

/// 消す前の説明
function warning(list: UsbFile[]) {
  const extra = list.filter((f) => !f.inLibrary).length;
  return "ごみ箱には入らず、すぐに消えます。PC の保存先の曲はそのままです。"
    + (extra ? `\n\nこのうち ${extra} 曲は USB にだけあり、保存先に同じ名前の曲がありません。` : "")
    + (usb.others ? `\n\n曲（m4a / mp3）ではない ${usb.others} 個のファイルは残します。` : "");
}

export async function openUsb(t: "copy" | "clean" = tab) {
  tab = t;
  $("usbPanel").hidden = false;
  last = "";
  render();
  await usb.scan(ctx.folder());
}

function bindUsb() {
  usb.titleFromName = localStorage.getItem("usbTitleFromName") !== "0";
  input("usTitle").checked = usb.titleFromName;
  input("usTitle").addEventListener("change", () => { usb.titleFromName = input("usTitle").checked; localStorage.setItem("usbTitleFromName", usb.titleFromName ? "1" : "0"); });
  document.querySelectorAll<HTMLInputElement>('input[name="usMode"]').forEach((r) => {
    r.checked = r.value === mode;
    r.addEventListener("change", () => { mode = r.value as Mode; localStorage.setItem("usbMode", mode); render(); });
  });
  document.querySelectorAll<HTMLButtonElement>("#usTab button").forEach((b) => b.addEventListener("click", () => { tab = b.dataset.tab as typeof tab; render(); $("usList").scrollTop = 0; }));
  $("usVolume").addEventListener("change", (e) => { usb.root = (e.target as HTMLSelectElement).value; usb.scan(); });
  $("usSearch").addEventListener("input", renderSoon);
  for (const id of ["usShow", "usOnlyExtra"]) $(id).addEventListener("change", render);
  $("usAll").addEventListener("click", () => { if (tab === "copy") usb.pick(shownSongs(), true); else { for (const f of shownFiles()) f.checked = true; render(); } });
  $("usNone").addEventListener("click", () => { if (tab === "copy") usb.pick(shownSongs(), false); else { for (const f of shownFiles()) f.checked = false; render(); } });
  $("usList").addEventListener("change", (ev) => {
    const e = ev.target as HTMLInputElement, d = e.dataset;
    last = "";                         // チェックは画面のほうが先に変わっているので、必ず描き直す
    if (d.ch !== undefined) usb.pick(shownSongs().filter((s) => s.channel === d.ch), e.checked);
    else if (d.id !== undefined) usb.pick(usb.songs.filter((s) => s.id === d.id), e.checked);
    else { for (const f of d.dir !== undefined ? shownFiles().filter((x) => x.dir === d.dir) : usb.files.filter((x) => x.rel === d.rel)) f.checked = e.checked; render(); }
  });
  $("usRescan").addEventListener("click", () => usb.scan(ctx.folder()));
  $("usStop").addEventListener("click", () => usb.stop());
  $("usFailures").addEventListener("click", () => showFailures(usb.failures));
  $("usClose").addEventListener("click", () => { $("usbPanel").hidden = true; });
  $("usStart").addEventListener("click", async () => {
    if (mode === "replaceAll" && usb.files.length) {
      const ok = await ask(`「${usb.volume?.name}」の ${usb.files.length} 曲を消して、${usb.jobs(mode).length} 曲を入れ直します。\n\n${warning(usb.files)}`, { title: "全部消して入れ直す", kind: "warning", okLabel: "消して入れ直す", cancelLabel: "キャンセル" });
      if (!ok) return;
    }
    await usb.start(mode);
  });
  const del = async (list: UsbFile[], label: string) => {
    if (list.length && await ask(`「${usb.volume?.name}」から ${list.length} 曲を削除します。\n\n${warning(list)}`, { title: label, kind: "warning", okLabel: label, cancelLabel: "キャンセル" })) await usb.remove(list);
  };
  $("usDelete").addEventListener("click", () => del(usb.files.filter((f) => f.checked), "削除"));
  $("usDeleteAll").addEventListener("click", () => del(usb.files, "全部削除"));
}

// ---------------------------------------------------------------- タグを整える（保存先の曲のタイトルをファイル名にそろえる・化けそうな文字を直す）
interface TagJob { path: string; base: string; list: Change[]; meta: string; error?: string }
let tgItems: RnItem[] = [];
let tgJobs: TagJob[] = [];
let tgRun = 0;                         // いま動いている仕事の番号（窓を閉じる・やり直すと変わる）
let tgBusy = "";
let tgResult = "";
let tgWriting = false;

function tgRender() {
  $("tgStatus").textContent = tgBusy || tgResult;
  button("tgApply").disabled = !!tgBusy || !tgJobs.some((j) => !j.error);
  button("tgApply").textContent = tgJobs.length ? `${tgJobs.length} 曲を書き換える` : "書き換える";
  button("tgClose").textContent = tgWriting ? "中止" : "閉じる";
  for (const id of ["tgTitle", "tgRepair"]) input(id).disabled = tgWriting;
  if (tgBusy && !tgWriting) return;
  $("tgList").innerHTML = tgJobs.slice(0, 500).map((j) => `<div class="us"><span class="body"><span class="nm">${esc(j.base)}</span>`
    + j.list.filter((c) => c.key !== "synopsis").map((c) => ["comment", "description"].includes(c.key) ? `<span class="sub">${tagLabel(c.key)}の濁点を 1 文字に</span>`
      : `<span class="sub">${tagLabel(c.key)}: ${esc(c.from || "（なし）")} → <b>${esc(c.to)}</b></span>`).join("")
    + (j.error ? `<span class="sub err">${esc(j.error)}</span>` : "") + `</span></div>`).join("")
    + (tgJobs.length > 500 ? `<div class="us">ほか ${tgJobs.length - 500} 曲</div>` : "")
    || `<div class="empty"><div>${tgBusy ? "" : "直すところのある曲はありません"}</div></div>`;
}

/// 4 本ずつ並べて進める。途中で run が変わったら止める
async function each<T>(list: T[], run: number, label: string, f: (x: T) => Promise<void>) {
  let next = 0, done = 0;
  const work = async () => { while (run === tgRun && next < list.length) { await f(list[next++]); done++; if (run === tgRun) { tgBusy = `${label} ${done} / ${list.length}`; $("tgStatus").textContent = tgBusy; } } };
  await Promise.all([work(), work(), work(), work()]);
}

async function tgScan() {
  const run = ++tgRun, opt = { title: input("tgTitle").checked, repair: input("tgRepair").checked };
  tgJobs = []; tgResult = ""; tgBusy = "曲の情報を読んでいます…";
  $("tgList").innerHTML = "";
  tgRender();
  const jobs: TagJob[] = [];
  let bad = 0;
  await each(tgItems, run, "曲の情報を読んでいます…", async (i) => {
    try {
      const t = forLibrary(parseMeta(await invoke<string>("song_meta", { ffmpegPath: ctx.ffmpeg(), path: i.path })), i.originalBase, opt);
      if (t.list.length) jobs.push({ path: i.path, base: i.originalBase, list: t.list, meta: composeMeta(t.tags) });
    } catch { bad++; }
  });
  if (run !== tgRun) return;
  tgJobs = jobs.sort((a, b) => a.path.localeCompare(b.path, "ja"));
  tgBusy = ""; tgResult = `${tgItems.length} 曲のうち ${jobs.length} 曲に直すところがあります` + (bad ? `・${bad} 曲は読めませんでした` : "");
  tgRender();
}

export async function openTags(items: RnItem[]) {
  if (!ctx.ffmpeg()) { await message("ffmpeg が必要です。窓の下の「GitHub から用意する」を押してください。", { kind: "warning" }); return; }
  tgItems = items;
  $("tagPanel").hidden = false;
  await tgScan();
}
export function closeTags() {
  tgRun++;                             // 読んでいる途中・書いている途中なら、いまの曲で止まる
  if (!tgWriting) $("tagPanel").hidden = true;
}

function bindTags() {
  for (const id of ["tgTitle", "tgRepair"]) $(id).addEventListener("change", tgScan);
  $("tgClose").addEventListener("click", closeTags);
  $("tgApply").addEventListener("click", async () => {
    const jobs = tgJobs.filter((j) => !j.error);
    if (tgBusy || !await ask(`${jobs.length} 曲のタグ（曲の中の情報）を書き換えます。\nファイル名・音声・カバー画像はそのままです。元には戻せません。`, { title: "タグを整える", okLabel: "書き換える", cancelLabel: "キャンセル" })) return;
    const run = ++tgRun, done = new Set<TagJob>();
    tgWriting = true; tgBusy = "書き換え中…"; tgRender();
    await each(jobs, run, "書き換え中…", async (j) => {
      try { await invoke("write_song_meta", { ffmpegPath: ctx.ffmpeg(), path: j.path, meta: j.meta }); done.add(j); } catch (e) { j.error = String(e); }
    });
    tgWriting = false; tgBusy = "";
    tgJobs = tgJobs.filter((j) => !done.has(j));
    const failed = tgJobs.filter((j) => j.error).length;
    tgResult = `${run === tgRun ? "" : "中止しました。"}${done.size} 曲のタグを書き換えました` + (failed ? `・${failed} 曲は失敗` : "");
    tgRender();
  });
}

export const isWorking = () => !!usb.working || tgWriting;
export function bindUsbAndTags(c: Context) { ctx = c; bindUsb(); bindTags(); }
