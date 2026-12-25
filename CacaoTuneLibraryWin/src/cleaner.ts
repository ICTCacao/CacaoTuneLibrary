// ファイル名の整理の決まりと、よく付いている語の検出（Mac 版 CleanRules.swift と同じ考え方。直すときは両方そろえる）。
// 画面にも Tauri にも触らない。

/// 整理の決まり 1 つ（正規表現 → 置き換え）。ファイルの形も Mac 版と同じ
export interface CleanRule {
  id: string; name: string;
  pattern: string;             // 正規表現
  replacement: string;
  ignoreCase: boolean;
  channel: string;             // このチャンネルだけに使う（空ならすべて）
  enabled: boolean;            // 「チェックした決まりを実行」に含める
}

export const newRule = (r: Partial<CleanRule>): CleanRule =>
  ({ id: crypto.randomUUID(), name: "", pattern: "", replacement: "", ignoreCase: false, channel: "", enabled: false, ...r });

/// 最初から入っている決まり。【】は中身ごとかカッコだけかを曲によって選ぶので、どちらもチェックなし
export const defaultRules = (): CleanRule[] => [
  newRule({ name: "【】を中身ごと削除", pattern: "【[^【】]*】", replacement: " " }),
  newRule({ name: "【】のカッコだけ削除", pattern: "[【】]", replacement: " " }),
  newRule({ name: "「」のカッコだけ削除", pattern: "[「」]", enabled: true }),
  newRule({ name: "『』のカッコだけ削除", pattern: "[『』]", enabled: true }),
  newRule({ name: "（）を中身ごと削除", pattern: "（[^（）]*）|\\([^()]*\\)", replacement: " " }),
  newRule({ name: "[ ] を中身ごと削除", pattern: "\\[[^\\[\\]]*\\]", replacement: " " }),
  newRule({ name: "「Cover By 〜」を削除", pattern: "\\s*Cover By [^｜|（(]+", ignoreCase: true }),
  newRule({ name: "続いた空白を 1 つにする", pattern: "[ 　]{2,}", replacement: " " }),
];

export const escapeRegex = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
export const escapeTemplate = (s: string) => s.replace(/\$/g, "$$$$");

/// 正規表現を作る。\p{L} が使えるよう u を付け、u では書けない式（\- など）なら付けずに作り直す
export function compile(pattern: string, ignoreCase: boolean): RegExp {
  const f = ignoreCase ? "gi" : "g";
  try { return new RegExp(pattern, f + "u"); } catch { return new RegExp(pattern, f); }
}

const nfc = (s: string) => s.normalize("NFC");
export const applies = (r: CleanRule, channel: string) => !r.channel || nfc(r.channel) === nfc(channel);

/// 語を取り除いたあとの後片づけ。続いた空白・続いた区切り・端に残った区切りや空のカッコを取る
const TIDY: [RegExp, string][] = [
  [/（\s*）|\(\s*\)|【\s*】|\[\s*\]/g, " "],
  [/([｜|⧸])(?:\s*[｜|⧸])+/g, "$1"],
  [/\s+[-–—]\s*(?=[｜|⧸])|(?<=[｜|⧸])\s*[-–—]\s+/g, " "],
  [/\s+[-–—](?:\s+[-–—])+\s+/g, " - "],
  [/^(?:\s|[｜|⧸]|[-–—]\s)+/g, ""],
  [/(?:\s|[｜|⧸]|(?<=\s)[-–—])+$/g, ""],
  [/[ 　]{2,}/g, " "],
];
export const tidy = (s: string) => TIDY.reduce((t, [re, to]) => t.replace(re, to), s).trim();

/// 決まりを順にかける。tidyUp なら、変わった名前だけ後片づけする
export function applyRules(rules: [CleanRule, RegExp][], name: string, channel: string, tidyUp: boolean): string {
  let s = name;
  for (const [r, re] of rules) if (applies(r, channel)) s = s.replace(re, r.replacement);
  return s !== name && tidyUp ? tidy(s) : s;
}

/// チャンネルの中の多くの曲名に付いている語
export interface CommonPhrase { channel: string; text: string; count: number; total: number; example: string }
/// 半分以上の曲に付いていれば、最初からチェックしておく
export const isLikely = (p: CommonPhrase) => p.count * 2 >= p.total;

/// ほかの語の一部は消さない（「MissTune」で「MissTunes」を壊さない）
export function phrasePattern(text: string): string {
  const cs = [...text];
  const word = (c: string) => /[\p{L}\p{N}]/u.test(c);
  return (word(cs[0]) ? "(?<![\\p{L}\\p{N}])" : "") + escapeRegex(text) + (word(cs[cs.length - 1]) ? "(?![\\p{L}\\p{N}＆&])" : "");
}
export const phraseRule = (p: CommonPhrase) =>
  newRule({ name: `「${p.text}」を削除`, pattern: phrasePattern(p.text), replacement: " ", channel: p.channel, enabled: true });

const BRACKET = /【[^【】]*】|\[[^\[\]]*\]|（[^（）]*）|\([^()]*\)/g;
const SPLIT = /[｜|⧸／「」『』\u0000]|\s+[-–—]\s+|　|\s{2,}/g;

function pieces(name: string): Set<string> {
  const out = new Set<string>();
  const add = (s: string) => {
    const t = s.trim();
    if ([...t].length >= 2 && /\p{L}/u.test(t)) out.add(t);   // 数字や記号だけのものは曲の番号など
  };
  for (const m of name.match(BRACKET) ?? []) add(m);
  for (const seg of name.replace(BRACKET, "\0").replace(SPLIT, "\0").split("\0")) {
    add(seg);
    // 「学生街の喫茶店 Cover By 叶苗」のように、空白だけで付いている語も拾う
    const words = seg.split(" ").filter(Boolean);
    for (let k = 1; k <= Math.min(5, words.length - 1); k++) {
      add(words.slice(-k).join(" "));
      add(words.slice(0, k).join(" "));
    }
  }
  return out;
}

/// 曲名を区切り（｜ / - 空白 カッコ）で分けて、同じ語が何曲に付いているかを数える
export function findPhrases(names: string[], channel: string): CommonPhrase[] {
  const total = names.length;
  const least = Math.max(3, Math.ceil(total * 0.05));
  if (total < least) return [];
  const counts = new Map<string, number>();
  for (const n of names) for (const p of pieces(n)) counts.set(p, (counts.get(p) ?? 0) + 1);
  const len = (s: string) => [...s].length;
  // 長い語から決める。同じ曲に付いている短い語（「By 叶苗」と「Cover By 叶苗」）は、長いほうだけ残す
  const kept: [string, number][] = [];
  const sorted = [...counts].filter(([, c]) => c >= least).sort((a, b) => len(b[0]) - len(a[0]) || (a[0] < b[0] ? 1 : -1));
  for (const [t, c] of sorted) if (!kept.some(([k, kc]) => k.includes(t) && kc >= c * 0.8)) kept.push([t, c]);
  return kept.sort((a, b) => b[1] - a[1] || len(b[0]) - len(a[0])).slice(0, 25).flatMap(([text]) => {
    // 数は、実際に消える曲で数え直す
    const re = new RegExp(phrasePattern(text), "u");
    const hit = names.filter((n) => re.test(n));
    return hit.length >= least ? [{ channel, text, count: hit.length, total, example: hit[0] }] : [];
  });
}
