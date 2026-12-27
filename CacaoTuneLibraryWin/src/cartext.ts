// 車のナビなどで化けそうな文字を見つけて、表示できる文字に直す（Mac 版 CarText.swift と同じ結果になるようにそろえる）。
// 目安は「日本の Shift_JIS（CP932）にある文字か」と「濁点が 1 文字にまとまっているか（NFC）」

/// 見た目の近い文字に置き換えるもの
const TABLE: Record<string, string> = {
  "\u29F8": "／", "\u2044": "／", "\u2215": "／",
  "\u301C": "～", "\u2212": "－", "\u2014": "―", "\u2016": "∥",
  "\u00A5": "￥", "\u00D8": "O", "\u00F8": "o",
  "\u00A2": "￠", "\u00A3": "￡", "\u00AC": "￢",
  "\u5653": "嘘", "\u6BCF": "毎",
  "\u3099": "゛", "\u309A": "゜",
};

/// CP932 で書ける文字の表（全部の 2 バイト文字を読んで作る）
const CP932 = (() => {
  const set = new Set<string>(), dec = new TextDecoder("shift_jis"), b: number[] = [];
  for (let c = 0xA1; c <= 0xDF; c++) b.push(c);                         // 半角カナ
  for (let h = 0x81; h <= 0xFC; h++) {
    if ((h >= 0xA0 && h <= 0xDF) || (h >= 0xF0 && h <= 0xF9)) continue;  // F0〜F9 は外字
    for (let l = 0x40; l <= 0xFC; l++) if (l !== 0x7F) b.push(h, l);
  }
  for (const c of dec.decode(new Uint8Array(b))) if (c > "\u007F" && c !== "\uFFFD") set.add(c);
  return set;
})();

export const isSafe = (c: string) => c <= "\u007F" || (!(c in TABLE) && CP932.has(c));

/// 1 文字を直す。直しようのない漢字などはそのまま返し、絵文字などは空にする
function fix(c: string): string {
  if (isSafe(c)) return c;
  if (c in TABLE) return TABLE[c];
  let k = c.normalize("NFKC");
  if (k === c) k = c.normalize("NFD").replace(/\p{M}/gu, "");
  if (k && [...k].every(isSafe)) return k;
  return /[\p{Alphabetic}\p{Ideographic}]/u.test(c) ? c : "";
}

const trim = (s: string) => s.replace(/^[\p{Zs}\t]+|[\p{Zs}\t]+$/gu, "");

/// 化けそうな文字を直し、余った空白も片づける（USB にコピーするときの名前とタグ）
export const clean = (s: string) =>
  s.split("\n").map((l) => trim([...l.normalize("NFC")].map(fix).join("").replace(/ {2,}/g, " "))).join("\n");

/// 化けそうな文字があるときだけ直す（棚の中の曲を直すとき。問題のない名前の空白には触らない）
export function repair(s: string): string {
  const n = s.normalize("NFC");
  return [...n].some((c) => fix(c) !== c) ? clean(n) : n;
}

/// 直しても残る、化けるかもしれない文字
export const remaining = (s: string) => [...new Set([...clean(s)].filter((c) => !isSafe(c)))];

/// 化けそうなところの説明
export function describe(s: string): string[] {
  const n = s.normalize("NFC"), out = new Set<string>();
  if (n !== s) out.add("濁点などを 1 文字に");
  for (const c of n) {
    if (isSafe(c)) continue;
    const f = fix(c);
    out.add(f === c ? `${c} は代わりの字がない` : f ? `${c} → ${f}` : /\p{Default_Ignorable_Code_Point}/u.test(c) ? "見えない文字を消す" : `${c} を消す`);
  }
  return [...out];
}

/// USB（FAT / exFAT / NTFS）で使える名前にする
export function fileName(s: string): string {
  const wide: Record<string, string> = { "/": "／", "\\": "＼", ":": "：", "*": "＊", "?": "？", '"': "”", "<": "＜", ">": "＞", "|": "｜" };
  const o = [...clean(s)].map((c) => wide[c] ?? (c < " " || c === "\u007F" ? "" : c)).join("").replace(/[. ]+$/, "");
  return o || "名前なし";
}
