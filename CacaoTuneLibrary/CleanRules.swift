import Foundation
import Observation

/// アプリが覚えておくもの（決まり・履歴・索引）の置き場所
enum AppSupport {
    static var dir: URL {
        // 動作確認用: 本物の決まり・履歴を触らずに試すため、環境変数で差し替える
        if let p = ProcessInfo.processInfo.environment["CACAOTUNELIBRARY_SUPPORT"], !p.isEmpty { return URL(fileURLWithPath: p, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CacaoTuneLibrary", isDirectory: true)
    }
}

/// ファイル名の整理の決まり 1 つ（正規表現 → 置き換え）
struct CleanRule: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var pattern: String                // 正規表現
    var replacement = ""
    var ignoreCase = false
    var channel = ""                   // このチャンネルだけに使う（空ならすべて）
    var enabled = false                // 「チェックした決まりを実行」に含める

    func regex() throws -> NSRegularExpression {
        try NSRegularExpression(pattern: pattern, options: ignoreCase ? [.caseInsensitive] : [])
    }

    func applies(to channel: String) -> Bool {
        self.channel.isEmpty || self.channel.precomposedStringWithCanonicalMapping == channel.precomposedStringWithCanonicalMapping
    }

    /// 最初から入っている決まり。【】は中身ごとかカッコだけかを曲によって選ぶので、どちらもチェックなし
    static var defaults: [CleanRule] {
        [
            CleanRule(name: "【】を中身ごと削除", pattern: "【[^【】]*】", replacement: " "),
            CleanRule(name: "【】のカッコだけ削除", pattern: "[【】]", replacement: " "),
            CleanRule(name: "「」のカッコだけ削除", pattern: "[「」]", enabled: true),
            CleanRule(name: "『』のカッコだけ削除", pattern: "[『』]", enabled: true),
            CleanRule(name: "（）を中身ごと削除", pattern: "（[^（）]*）|\\([^()]*\\)", replacement: " "),
            CleanRule(name: "[ ] を中身ごと削除", pattern: "\\[[^\\[\\]]*\\]", replacement: " "),
            CleanRule(name: "「Cover By 〜」を削除", pattern: "\\s*Cover By [^｜|（(]+", ignoreCase: true),
            CleanRule(name: "続いた空白を 1 つにする", pattern: "[ 　]{2,}", replacement: " "),
        ]
    }
}

enum NameCleaner {
    /// 語を取り除いたあとの後片づけ。続いた空白・続いた区切り・端に残った区切りや空のカッコを取る
    static func tidy(_ s: String) -> String {
        var t = s
        for (p, r) in tidySteps {
            t = p.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: r)
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    private static let tidySteps: [(NSRegularExpression, String)] = [
        (#"（\s*）|\(\s*\)|【\s*】|\[\s*\]"#, " "),              // 空になったカッコ
        (#"([｜|⧸])(?:\s*[｜|⧸])+"#, "$1"),                     // 区切りが続いたら 1 つに
        (#"\s+[-–—]\s*(?=[｜|⧸])|(?<=[｜|⧸])\s*[-–—]\s+"#, " "), // 区切りの横に残った -
        (#"\s+[-–—](?:\s+[-–—])+\s+"#, " - "),
        (#"^(?:\s|[｜|⧸]|[-–—]\s)+"#, ""),                      // 先頭に残った区切り
        (#"(?:\s|[｜|⧸]|(?<=\s)[-–—])+$"#, ""),                 // 末尾に残った区切り
        (#"[ 　]{2,}"#, " "),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// 決まりを順にかける。`tidyUp` なら、変わった名前だけ後片づけする
    static func apply(_ rules: [(CleanRule, NSRegularExpression)], to name: String, channel: String, tidyUp: Bool) -> String {
        var s = name
        for (rule, re) in rules where rule.applies(to: channel) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: rule.replacement)
        }
        return s != name && tidyUp ? tidy(s) : s
    }
}

/// 決まりの一覧。変えたらすぐファイルに書く
@Observable
final class RuleStore {
    var rules: [CleanRule] { didSet { if rules != oldValue { save() } } }
    var saveError: String?

    private static var file: URL { AppSupport.dir.appendingPathComponent("rename-rules.json") }

    init() {
        guard let d = try? Data(contentsOf: Self.file) else { rules = CleanRule.defaults; return }
        if let r = try? JSONDecoder().decode([CleanRule].self, from: d) { rules = r; return }
        // 読めないファイルは上書きで失わないよう、別の名前で残しておく
        let bak = Self.file.deletingPathExtension().appendingPathExtension("broken-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: Self.file, to: bak)
        rules = CleanRule.defaults
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: AppSupport.dir, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            try enc.encode(rules).write(to: Self.file, options: .atomic)
            saveError = nil
        } catch { saveError = "決まりを保存できません: \(error.localizedDescription)" }
    }

    /// 見つけた語の決まりは、カッコの決まりより先にかかるよう上に入れる（同じものがあれば足さない）
    func addOnTop(_ new: [CleanRule]) {
        rules.insert(contentsOf: new.filter { n in !rules.contains { $0.pattern == n.pattern && $0.channel == n.channel } }, at: 0)
    }

    /// 消してしまった最初の決まりを足し直す。自分で作ったものは残す
    func restoreDefaults() {
        rules += CleanRule.defaults.filter { d in !rules.contains { $0.pattern == d.pattern && $0.channel.isEmpty } }
    }
}

/// チャンネルの中の多くの曲名に付いている語
struct CommonPhrase: Identifiable {
    let channel: String
    let text: String
    let count: Int                     // この語が付いている曲の数
    let total: Int                     // チャンネルの曲の数
    let example: String
    var id: String { channel + "/" + text }
    /// 半分以上の曲に付いていれば、最初からチェックしておく
    var isLikely: Bool { count * 2 >= total }

    /// ほかの語の一部は消さない（「MissTune」で「MissTunes」を壊さない）
    static func pattern(for text: String) -> String {
        func isWord(_ c: Character?) -> Bool { c.map { $0.isLetter || $0.isNumber } ?? false }
        return (isWord(text.first) ? #"(?<![\p{L}\p{N}])"# : "")
            + NSRegularExpression.escapedPattern(for: text)
            + (isWord(text.last) ? #"(?![\p{L}\p{N}＆&])"# : "")
    }

    var rule: CleanRule {
        CleanRule(name: "「\(text)」を削除", pattern: Self.pattern(for: text), replacement: " ", channel: channel, enabled: true)
    }

    // MARK: 探す

    private static let bracketRegex = try! NSRegularExpression(pattern: #"【[^【】]*】|\[[^\[\]]*\]|（[^（）]*）|\([^()]*\)"#)
    private static let splitRegex = try! NSRegularExpression(pattern: #"[｜|⧸／「」『』\u0000]|\s+[-–—]\s+|　|\s{2,}"#)

    /// 曲名を区切り（｜ / - 空白 カッコ）で分けて、同じ語が何曲に付いているかを数える
    static func find(in names: [String], channel: String) -> [CommonPhrase] {
        let total = names.count
        let least = max(3, Int((Double(total) * 0.05).rounded(.up)))
        guard total >= least else { return [] }
        var counts: [String: Int] = [:]
        for n in names { for p in pieces(of: n) { counts[p, default: 0] += 1 } }
        // 長い語から決める。同じ曲に付いている短い語（「By 叶苗」と「Cover By 叶苗」）は、長いほうだけ残す
        var kept: [(text: String, count: Int)] = []
        let sorted = counts.filter { $0.value >= least }.sorted { ($0.key.count, $0.key) > ($1.key.count, $1.key) }
        for (t, c) in sorted where !kept.contains(where: { $0.text.contains(t) && Double($0.count) >= Double(c) * 0.8 }) {
            kept.append((t, c))
        }
        return kept.sorted { ($0.count, $0.text.count) > ($1.count, $1.text.count) }.prefix(25).compactMap { k in
            // 数は、実際に消える曲で数え直す
            guard let re = try? NSRegularExpression(pattern: pattern(for: k.text)) else { return nil }
            let hit = names.filter { re.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
            guard hit.count >= least, let ex = hit.first else { return nil }
            return CommonPhrase(channel: channel, text: k.text, count: hit.count, total: total, example: ex)
        }
    }

    private static func pieces(of name: String) -> Set<String> {
        var out = Set<String>()
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespaces)
            guard t.count >= 2, t.contains(where: \.isLetter) else { return }   // 数字や記号だけのものは曲の番号など
            out.insert(t)
        }
        let ns = name as NSString
        for m in bracketRegex.matches(in: name, range: NSRange(location: 0, length: ns.length)) { add(ns.substring(with: m.range)) }
        let flat = bracketRegex.stringByReplacingMatches(in: name, range: NSRange(location: 0, length: ns.length), withTemplate: "\u{0}")
        let marked = splitRegex.stringByReplacingMatches(in: flat, range: NSRange(flat.startIndex..., in: flat), withTemplate: "\u{0}")
        for seg in marked.split(separator: "\u{0}") {
            add(String(seg))
            // 「学生街の喫茶店 Cover By 叶苗」のように、空白だけで付いている語も拾う
            let words = seg.split(separator: " ")
            guard words.count > 1 else { continue }
            for k in 1...min(5, words.count - 1) {
                add(words.suffix(k).joined(separator: " "))
                add(words.prefix(k).joined(separator: " "))
            }
        }
        return out
    }
}
