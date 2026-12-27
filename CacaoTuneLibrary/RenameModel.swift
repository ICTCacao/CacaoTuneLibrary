import Foundation
import AppKit
import Observation

/// 名前を付け直す 1 ファイル。拡張子と、末尾の動画 ID「 [xxxxxxxxxxx]」は変えない（一覧にも出さない）
@Observable
final class RenameItem: Identifiable {
    /// ファイル名の末尾の動画 ID（yt-dlp の %(id)s は 11 文字）。「題名[動画ID]」のように空白のないものもある
    static let idSuffixRegex = try! NSRegularExpression(pattern: #" ?\[[A-Za-z0-9_-]{11}\]$"#)

    let id = UUID()
    var url: URL                       // いまの場所
    let channel: String                // チャンネル名のフォルダ（直下なら空）
    var originalBase: String           // いまの名前（拡張子・動画 ID なし）
    var newBase: String                // 新しい名前（拡張子・動画 ID なし）
    let idSuffix: String               // 「 [動画ID]」。無ければ空。更新のとき自動で付け直す
    let ext: String
    var icon: NSImage?                 // Finder のアイコン（カバー画像）
    var error: String?                 // 更新できない理由

    init(url: URL, channel: String) {
        self.url = url
        self.channel = channel
        // Mac のディスク（HFS+）のファイル名は「ガ」が「カ＋濁点」に分かれている。正規表現が効くよう 1 文字に戻す
        let full = url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
        let (base, suffix) = Self.splitID(full)
        self.originalBase = base
        self.newBase = base
        self.idSuffix = suffix
        self.ext = url.pathExtension
    }

    /// 「題名 [動画ID]」→（題名, 「 [動画ID]」）
    static func splitID(_ name: String) -> (String, String) {
        let r = NSRange(name.startIndex..., in: name)
        if let m = idSuffixRegex.firstMatch(in: name, range: r), let range = Range(m.range, in: name) {
            return (String(name[..<range.lowerBound]), String(name[range]))
        }
        return (name, "")
    }

    var isChanged: Bool { newBase != originalBase }
    /// 実際のファイル名（拡張子なし）。隠している動画 ID を戻す
    var newFullBase: String {
        var b = newBase
        if !idSuffix.isEmpty, b.hasSuffix(idSuffix) { b.removeLast(idSuffix.count) }   // 手で ID を書いてしまっても二重にしない
        return b + idSuffix
    }
    var key: String { LibraryIndex.key(channel, url.lastPathComponent) }
    var newURL: URL { url.deletingLastPathComponent().appendingPathComponent(newFullBase).appendingPathExtension(ext) }
}

/// 保存先の中の m4a / mp3 を集めて、検索・置換や決まりで名前を作り、最後にまとめて書き換える。
/// アプリが動いている間は 1 つを持ち続け、窓を開き直してもすぐ出せるようにする
@Observable
final class RenameModel {
    struct Group: Identifiable {
        let channel: String            // 直下のファイルは ""
        let items: [RenameItem]
        var id: String { channel }
    }

    let folder: URL
    private let index: LibraryIndex
    let store: RuleStore

    private(set) var items: [RenameItem] = []
    private(set) var groups: [Group] = []
    var search = ""
    var replacement = ""
    var useRegex = false
    var ignoreCase = false
    var scope = ""                     // 置換・決まりの対象（空ならすべてのチャンネル）
    var showChangedOnly = false
    var tidyUp = true                  // 決まりをかけたあと、余った空白や区切りを片づける
    var regexError: String?
    var lastResult: String?
    var failures: [String] = []        // 更新・元に戻すで失敗した曲（画面で全部見せる）

    private(set) var changedCount = 0
    private(set) var errorCount = 0
    private(set) var repairCount = 0   // 化けそうな文字のある曲（対象のうち）
    private(set) var ready = false     // 一覧を 1 度でも出せたか
    private(set) var refreshing = false
    private(set) var folderMissing = false
    private(set) var busy: String?     // ファイル名を書き換えている間
    private(set) var lastBatch: RenameHistory.Batch?

    @ObservationIgnored private var byKey: [String: RenameItem] = [:]
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var generation = 0      // 書き換えの前に読んだ一覧を、後から当てはめないため
    @ObservationIgnored private var thumbTask: Task<Void, Never>?
    @ObservationIgnored private var validateQueued = false

    init(folder: URL, store: RuleStore) {
        self.folder = folder
        self.store = store
        index = LibraryIndex.shared(for: folder)
        lastBatch = RenameHistory.last(in: folder)
    }

    /// チャンネル名の一覧（直下のファイルは "" で、最後）
    var channels: [String] { groups.map(\.channel) }

    static func label(for channel: String) -> String { channel.isEmpty ? "（保存先の直下）" : channel }

    private var targets: [RenameItem] { scope.isEmpty ? items : items.filter { $0.channel == scope } }

    // MARK: 読み込み

    /// 前に作った索引ですぐ一覧を出し、そのあとフォルダの中身と突き合わせる
    func open() {
        guard !ready, !refreshing else { refresh(); return }
        refreshing = true
        DispatchQueue.global(qos: .userInitiated).async { [index, folder] in
            let made = index.load().map { e -> RenameItem in
                let dir = e.channel.isEmpty ? folder : folder.appendingPathComponent(e.channel, isDirectory: true)
                let i = RenameItem(url: dir.appendingPathComponent(e.name), channel: e.channel)
                i.icon = e.thumb.flatMap(NSImage.init(data:))
                return i
            }
            let sorted = Self.sorted(made)
            DispatchQueue.main.async {
                if !sorted.isEmpty { self.setItems(sorted) }
                self.refreshing = false
                self.refresh()
            }
        }
    }

    /// フォルダを読み直して、増えた曲・消えた曲だけ直す。書きかけの新しい名前は残す
    func refresh(reloadImages: Bool = false) {
        guard !refreshing, busy == nil else { refreshAgain = true; return }
        refreshing = true
        let gen = generation
        let existing = byKey
        thumbTask?.cancel()
        DispatchQueue.global(qos: .userInitiated).async { [index] in
            if reloadImages { index.forgetThumbs() }
            let found = index.sync()
            var next: [RenameItem] = []
            for f in found ?? [] {
                if let old = existing[f.key] { next.append(old) } else {
                    let i = RenameItem(url: f.url, channel: f.channel)
                    i.icon = index.entry(f.key)?.thumb.flatMap(NSImage.init(data:))
                    next.append(i)
                }
            }
            let same = next.count == existing.count && next.allSatisfy { existing[$0.key] === $0 }
            let sorted = same ? [] : Self.sorted(next)
            index.save()
            DispatchQueue.main.async {
                self.refreshing = false
                if gen != self.generation {
                    self.refreshAgain = true
                } else {
                    self.folderMissing = found == nil
                    if found != nil, !same { self.setItems(sorted) }
                    self.ready = true
                    if let found { self.loadThumbs(found) }
                }
                self.refreshIfNeeded()
            }
        }
    }

    private func refreshIfNeeded() {
        guard refreshAgain, !refreshing, busy == nil else { return }
        refreshAgain = false
        refresh()
    }

    private func loadThumbs(_ found: [LibraryIndex.Found]) {
        adoptIcons()
        thumbTask = Task.detached(priority: .utility) { [index] in
            await index.fillThumbs(found) { key, data in
                let img = data.flatMap(NSImage.init(data:))
                DispatchQueue.main.async { self.byKey[key]?.icon = img }
            }
            DispatchQueue.main.async { self.adoptIcons() }
        }
    }

    /// 索引にはあるのに一覧に出ていない画像を入れる（読んでいる間に名前が変わった曲や、もう 1 つの窓が読んだ曲）
    private func adoptIcons() {
        for i in items where i.icon == nil { i.icon = index.entry(i.key)?.thumb.flatMap(NSImage.init(data:)) }
    }

    private static func sorted(_ list: [RenameItem]) -> [RenameItem] {
        list.sorted { a, b in
            if a.channel != b.channel {
                if a.channel.isEmpty != b.channel.isEmpty { return b.channel.isEmpty }   // 直下は最後
                return a.channel.localizedStandardCompare(b.channel) == .orderedAscending
            }
            return a.originalBase.localizedStandardCompare(b.originalBase) == .orderedAscending
        }
    }

    private func setItems(_ list: [RenameItem]) {
        items = list
        rebuildKeys()
        var g: [Group] = []
        var start = 0
        for n in list.indices where n + 1 == list.count || list[n + 1].channel != list[n].channel {
            g.append(Group(channel: list[n].channel, items: Array(list[start...n])))
            start = n + 1
        }
        groups = g
        if !scope.isEmpty, !g.contains(where: { $0.channel == scope }) { scope = "" }
        ready = true
        validate()
    }

    private func rebuildKeys() {
        byKey = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: 検索・置換

    /// いまの「新しい名前」に対して置換をかける（何度でも重ねられる）
    func applyReplace() {
        regexError = nil
        let search = search.precomposedStringWithCanonicalMapping
        guard !search.isEmpty else { return }
        let opts: NSRegularExpression.Options = ignoreCase ? [.caseInsensitive] : []
        let re: NSRegularExpression
        do {
            re = try NSRegularExpression(pattern: useRegex ? search : NSRegularExpression.escapedPattern(for: search), options: opts)
        } catch {
            regexError = "正規表現が読めません: \(error.localizedDescription)"
            return
        }
        let with = useRegex ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
        edit("置換") { re.stringByReplacingMatches(in: $0.newBase, range: NSRange($0.newBase.startIndex..., in: $0.newBase), withTemplate: with) }
    }

    // MARK: 決まり

    /// 決まりをまとめてかける（新しい名前を作るだけ。ファイルは「更新」まで変わらない）
    func run(_ rules: [CleanRule]) {
        regexError = nil
        var ready: [(CleanRule, NSRegularExpression)] = []
        for r in rules {
            do { ready.append((r, try r.regex())) } catch {
                regexError = "「\(r.name)」の正規表現が読めません"
                return
            }
        }
        let tidy = tidyUp
        edit("決まり") { NameCleaner.apply(ready, to: $0.newBase, channel: $0.channel, tidyUp: tidy) }
    }

    func runEnabledRules() { run(store.rules.filter(\.enabled)) }

    /// 車のナビなどで化けそうな文字（⧸・絵文字・飾り文字など）を直す
    func repairNames() { edit("化けそうな文字") { CarText.repair($0.newBase) } }
    func countRepairs() { repairCount = targets.filter { CarText.needsRepair($0.newBase) }.count }

    /// いまの検索・置換の欄を決まりにする
    func ruleFromSearch() -> CleanRule {
        CleanRule(name: replacement.isEmpty ? "「\(search)」を削除" : "「\(search)」→「\(replacement)」",
                  pattern: useRegex ? search : NSRegularExpression.escapedPattern(for: search),
                  replacement: useRegex ? replacement : NSRegularExpression.escapedTemplate(for: replacement),
                  ignoreCase: ignoreCase, channel: scope, enabled: true)
    }

    /// 対象のチャンネルで、多くの曲名に付いている語を探す
    func findPhrases() -> [CommonPhrase] {
        groups.filter { scope.isEmpty || $0.channel == scope }
            .flatMap { g in CommonPhrase.find(in: g.items.map(\.newBase), channel: g.channel) }
    }

    // MARK: 書き換える前の「1 つ戻す」

    @ObservationIgnored private var undoStack: [[(RenameItem, String)]] = []
    private(set) var undoLabels: [String] = []

    /// 対象の曲の新しい名前をまとめて変え、変わったぶんを覚えておく
    private func edit(_ label: String, all: Bool = false, _ make: (RenameItem) -> String) {
        guard busy == nil else { return }
        var before: [(RenameItem, String)] = []
        for i in all ? items : targets {
            let n = make(i)
            if n != i.newBase {
                before.append((i, i.newBase))
                i.newBase = n
            }
        }
        lastResult = before.isEmpty ? "\(label): 当てはまる曲はありません" : "\(label): \(before.count) 曲の名前を直しました（まだ書き換えていません）"
        if !before.isEmpty {
            undoStack.append(before)
            undoLabels.append(label)
        }
        validate()
    }

    func undoEdit() {
        guard busy == nil, let last = undoStack.popLast() else { return }
        undoLabels.removeLast()
        for (i, old) in last { i.newBase = old }
        lastResult = nil
        validate()
    }

    private func clearUndo() { undoStack = []; undoLabels = [] }

    func resetAll() { edit("すべて元に戻す", all: true) { $0.originalBase }; lastResult = nil }

    /// 問題のある行だけ元の名前に戻す（残りは更新できるようになる）
    func resetErrors() { edit("問題のある行を戻す", all: true) { $0.error == nil ? $0.newBase : $0.originalBase } }

    func reset(_ item: RenameItem) {
        item.newBase = item.originalBase
        validate()
    }

    // MARK: 確認

    /// 1 文字打つたびに全曲を見直さないよう、まとめて 1 回にする
    func validateSoon() {
        guard !validateQueued else { return }
        validateQueued = true
        DispatchQueue.main.async {
            self.validateQueued = false
            self.validate()
        }
    }

    /// 変えた曲について、空・使えない文字・同じフォルダ内の重複、を見て error を付ける。
    /// ディスクは見ない（一覧にない同名のファイルがあれば、更新のときに失敗として出る。上書きはしない）
    func validate() {
        func key(_ i: RenameItem, _ base: String) -> String { LibraryIndex.key(i.channel, base + "." + i.ext).lowercased() }
        countRepairs()
        let changed = items.filter(\.isChanged)
        var current: [String: RenameItem] = [:]
        var names: [String: Int] = [:]
        if !changed.isEmpty {
            for i in items {
                current[key(i, i.originalBase + i.idSuffix)] = i
                names[key(i, i.newFullBase), default: 0] += 1
            }
        }
        var errors = 0
        for i in items {
            var e: String?
            if i.isChanged {
                let name = i.newBase.trimmingCharacters(in: .whitespaces)
                let k = key(i, i.newFullBase)
                if name.isEmpty { e = "名前が空です" }
                else if name.hasPrefix(".") { e = "先頭に . は使えません" }
                else if name.contains("/") || name.contains(":") { e = "/ と : は使えません（／ や ： に）" }
                else if names[k, default: 0] > 1 { e = "同じフォルダに同じ名前があります" }
                else if let other = current[k], other !== i { e = "その名前のファイルが既にあります" }
            }
            if i.error != e { i.error = e }
            if e != nil { errors += 1 }
        }
        changedCount = changed.count
        errorCount = errors
    }

    // MARK: 更新

    /// 変わった分だけ実際に名前を変える。元に戻せるよう、始める前に記録を残す
    func commit() {
        validate()
        guard errorCount == 0, changedCount > 0, busy == nil else { return }
        let work = items.filter(\.isChanged).map { i in
            (item: i, pair: RenameHistory.Pair(channel: i.channel, from: i.url.lastPathComponent, to: i.newURL.lastPathComponent))
        }
        var batch = RenameHistory.Batch(folder: folder.path, pairs: work.map(\.pair))
        do { try RenameHistory.put(batch) } catch {
            lastResult = "元に戻すための記録を残せないので、書き換えていません: \(error.localizedDescription)"
            return
        }
        begin("ファイル名を書き換えています…")
        DispatchQueue.global(qos: .userInitiated).async { [index] in
            var done: [(RenameItem, RenameHistory.Pair)] = []
            var failed: [String] = []
            for (item, p) in work {
                do {
                    try RenameHistory.move(in: self.dir(p.channel), from: p.from, to: p.to)
                    index.renamed(channel: p.channel, from: p.from, to: p.to)
                    done.append((item, p))
                } catch { failed.append("\(p.from): \(error.localizedDescription)") }
            }
            batch.pairs = done.map(\.1)
            try? RenameHistory.put(batch)
            index.save()
            DispatchQueue.main.async {
                for (i, p) in done {
                    i.url = self.dir(p.channel).appendingPathComponent(p.to)
                    i.originalBase = RenameItem.splitID(i.url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping).0
                    i.newBase = i.originalBase
                }
                self.finish("\(done.count) 件の名前を変えました", failed)
            }
        }
    }

    /// いちばん新しい更新を、元のファイル名に戻す。続けて押せば、その前の回へさかのぼれる
    func undoLastCommit() {
        guard busy == nil, let batch = RenameHistory.last(in: folder) else { return }
        guard FileManager.default.fileExists(atPath: folder.path) else {
            lastResult = "保存先が見つかりません（ディスクはつながっていますか）"
            return
        }
        begin("元の名前に戻しています…")
        DispatchQueue.global(qos: .userInitiated).async { [index] in
            var done: [RenameHistory.Pair] = []
            var failed: [String] = []
            for p in batch.pairs.reversed() {
                do {
                    try RenameHistory.move(in: self.dir(p.channel), from: p.to, to: p.from)
                    index.renamed(channel: p.channel, from: p.to, to: p.from)
                    done.append(p)
                } catch { failed.append("\(p.to): \(error.localizedDescription)") }
            }
            try? RenameHistory.remove(batch.id)
            index.save()
            DispatchQueue.main.async {
                for p in done {
                    guard let i = self.byKey[LibraryIndex.key(p.channel, p.to)] else { continue }
                    let edited = i.isChanged
                    i.url = self.dir(p.channel).appendingPathComponent(p.from)
                    i.originalBase = RenameItem.splitID(i.url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping).0
                    if !edited { i.newBase = i.originalBase }     // 書きかけの名前は残す
                }
                self.finish("\(done.count) 件を元の名前に戻しました", failed)
            }
        }
    }

    private func dir(_ channel: String) -> URL {
        channel.isEmpty ? folder : folder.appendingPathComponent(channel, isDirectory: true)
    }

    private func begin(_ message: String) {
        busy = message
        lastResult = nil
        failures = []
        generation += 1
        thumbTask?.cancel()
    }

    private func finish(_ message: String, _ failed: [String]) {
        busy = nil
        generation += 1
        clearUndo()
        lastBatch = RenameHistory.last(in: folder)
        failures = failed
        setItems(Self.sorted(items))
        lastResult = failed.isEmpty ? message : message + "（\(failed.count) 件は失敗）"
        refreshAgain = true
        refreshIfNeeded()
    }
}
