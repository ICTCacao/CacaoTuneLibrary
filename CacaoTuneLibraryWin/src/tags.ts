// 曲のタグ（ffmpeg の ffmetadata 形式）を読み、直して書く形にする（Mac 版 TagModel.swift と同じ考え方）
import { clean, repair } from "./cartext.ts";

export type Tags = Record<string, string>;
/// 車やミュージックに出る項目
const SHOWN = ["title", "artist", "album", "album_artist", "genre", "date", "track"];
const LONG = ["comment", "description", "synopsis"];
/// 書き出すときに ffmpeg が作るもの
const MADE = ["major_brand", "minor_version", "compatible_brands", "encoder"];

/// key=value（= ; # \ 改行 は \ でエスケープ）を辞書にする。[CHAPTER] から先は曲全体のタグではない
export function parseMeta(s: string): Tags {
  const tags: Tags = {};
  let key: string | null = null, cur = "", escaping = false;
  const end = () => { if (key !== null) tags[key.toLowerCase()] = cur; };
  for (const c of s) {
    if (escaping) { cur += c; escaping = false; }
    else if (c === "\\") escaping = true;
    else if (c === "\n") {
      if (key === null && cur.startsWith("[")) return tags;
      end(); key = null; cur = "";
    } else if (c === "=" && key === null) { key = cur; cur = ""; }
    else cur += c;
  }
  end();
  return tags;
}

const escMeta = (s: string) => s.replace(/\r\n/g, "\n").replace(/[=;#\\\n]/g, "\\$&");
export function composeMeta(t: Tags): string {
  return ";FFMETADATA1\n" + Object.keys(t).filter((k) => !MADE.includes(k) && t[k]).sort().map((k) => `${escMeta(k)}=${escMeta(t[k].normalize("NFC"))}\n`).join("");
}

export interface Change { key: string; from: string; to: string }
const LABEL: Tags = { title: "タイトル", artist: "アーティスト", album: "アルバム", album_artist: "アルバムアーティスト", genre: "ジャンル", date: "日付", track: "トラック番号", comment: "コメント", description: "説明", synopsis: "説明" };
export const tagLabel = (k: string) => LABEL[k] ?? k;

function changes(old: Tags, make: (k: string, v: string) => string, title?: string): { tags: Tags; list: Change[] } {
  const tags: Tags = { ...old }, list: Change[] = [];
  if (title !== undefined) tags.title = title;
  for (const k of Object.keys(tags)) {
    if (MADE.includes(k)) continue;
    tags[k] = make(k, tags[k]);
    if (tags[k] !== (old[k] ?? "")) list.push({ key: k, from: old[k] ?? "", to: tags[k] });
  }
  return { tags, list };
}

/// USB に入れる曲のタグ。title があればタイトルをそれにする
export const forUsb = (old: Tags, title?: string) =>
  changes(old, (k, v) => (SHOWN.includes(k) || LONG.includes(k) ? clean(v) : v.normalize("NFC")), title);

/// 保存先の曲のタグ。base はファイル名（動画 ID なし）
export function forLibrary(old: Tags, base: string, opt: { title: boolean; repair: boolean }) {
  const name = base.normalize("NFC").trim();
  // 化けそうな文字を直しただけの違いは、ずれとみなさない
  const differs = opt.title && clean(name) !== clean(old.title ?? "");
  return changes(old, (k, v) => (!opt.repair ? v : SHOWN.includes(k) ? repair(v) : v.normalize("NFC")), differs ? name : undefined);
}
