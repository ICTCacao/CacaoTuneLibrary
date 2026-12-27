import Foundation

/// 車のナビなどで化けそうな文字を見つけて、表示できる文字に直す。
/// 目安は「日本の Shift_JIS（CP932）にある文字か」と「濁点が 1 文字にまとまっているか（NFC）」
enum CarText {
    private static let cp932 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosJapanese.rawValue)))

    /// 見た目の近い文字に置き換えるもの
    private static let table: [Unicode.Scalar: String] = [
        "\u{29F8}": "／", "\u{2044}": "／", "\u{2215}": "／",      // ⧸ ⁄ ∕
        "\u{301C}": "～", "\u{2212}": "－", "\u{2014}": "―", "\u{2016}": "∥",
        "\u{00A5}": "￥", "\u{00D8}": "O", "\u{00F8}": "o",
        "\u{00A2}": "￠", "\u{00A3}": "￡", "\u{00AC}": "￢",
        "\u{5653}": "嘘", "\u{6BCF}": "毎",                        // 噓 每
        "\u{3099}": "゛", "\u{309A}": "゜",                        // 1 文字にまとまらない濁点・半濁点
    ]

    private static var cache: [Unicode.Scalar: Bool] = [:]
    private static let lock = NSLock()

    /// そのまま表示できそうな文字か
    static func isSafe(_ c: Unicode.Scalar) -> Bool {
        if c.isASCII { return true }
        if table[c] != nil || (0xE000...0xF8FF).contains(c.value) { return false }   // 外字は機器ごとに違うので使えない
        lock.lock(); defer { lock.unlock() }
        if let s = cache[c] { return s }
        let s = String(c).canBeConverted(to: cp932)
        cache[c] = s
        return s
    }

    /// 1 文字を直す。直しようのない漢字などはそのまま返し、絵文字などは空にする
    private static func fix(_ c: Unicode.Scalar) -> String {
        if isSafe(c) { return String(c) }
        if let t = table[c] { return t }
        let one = String(c)
        var k = one.precomposedStringWithCompatibilityMapping       // 𝑴 → M
        if same(k, one) {                                           // é → e
            k = String(String.UnicodeScalarView(one.decomposedStringWithCanonicalMapping.unicodeScalars.filter { $0.properties.canonicalCombiningClass == .notReordered }))
        }
        if !k.isEmpty, k.unicodeScalars.allSatisfy(isSafe) { return k }
        return c.properties.isAlphabetic || c.properties.isIdeographic ? one : ""
    }

    /// 化けそうな文字を直し、余った空白も片づける（USB にコピーするときの名前とタグ）
    static func clean(_ s: String) -> String {
        s.components(separatedBy: "\n").map { line in
            var o = ""
            for c in line.precomposedStringWithCanonicalMapping.unicodeScalars { o += fix(c) }
            return o.replacingOccurrences(of: "  +", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
    }

    /// 化けそうな文字があるときだけ直す（棚の中の曲を直すとき。問題のない名前の空白には触らない）
    static func repair(_ s: String) -> String {
        let n = s.precomposedStringWithCanonicalMapping
        return n.unicodeScalars.contains { !isSafe($0) && !same(fix($0), String($0)) } ? clean(n) : n
    }

    /// repair で変わるか
    static func needsRepair(_ s: String) -> Bool { !same(repair(s), s) }

    /// 直しても残る、化けるかもしれない文字
    static func remaining(_ s: String) -> [String] {
        var seen: [String] = []
        for c in clean(s).unicodeScalars where !isSafe(c) && !seen.contains(String(c)) { seen.append(String(c)) }
        return seen
    }

    /// 化けそうなところの説明（「⧸ → ／」「🔥 を消す」「濁点を 1 文字に」）
    static func describe(_ s: String) -> [String] {
        var out: [String] = []
        let n = s.precomposedStringWithCanonicalMapping
        if !same(n, s) { out.append("濁点などを 1 文字に") }
        for c in n.unicodeScalars where !isSafe(c) {
            let f = fix(c)
            let invisible = c.properties.isDefaultIgnorableCodePoint
            let t = same(f, String(c)) ? "\(c) は代わりの字がない" : f.isEmpty ? (invisible ? "見えない文字を消す" : "\(c) を消す") : "\(c) → \(f)"
            if !out.contains(t) { out.append(t) }
        }
        return out
    }

    /// USB（FAT / exFAT / NTFS）で使える名前にする
    static func fileName(_ s: String) -> String {
        let wide: [Character: String] = ["/": "／", "\\": "＼", ":": "：", "*": "＊", "?": "？", "\"": "”", "<": "＜", ">": "＞", "|": "｜"]
        var o = ""
        for ch in clean(s) {
            if let w = wide[ch] { o += w } else if ch.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) { o.append(ch) }
        }
        while let l = o.last, l == "." || l == " " { o.removeLast() }
        return o.isEmpty ? "名前なし" : o
    }

    /// 文字の並びそのものが同じか。Swift の == は「カ＋゛」と「ガ」を同じとみなすので、濁点の違いはこれで比べる
    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
}
