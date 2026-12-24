import Foundation
import Observation

/// お気に入りチャンネルの最新一覧の 1 本
struct ChannelVideo: Codable, Identifiable, Equatable {
    let id: String             // 動画 ID
    var title: String
    let duration: Int?         // 秒
    let viewCount: Int?
    let liveStatus: String?    // is_live / is_upcoming など
    let availability: String?  // subscriber_only など
    let date: String?          // YYYYMMDD。YouTube の「3 日前」から計算した、おおよその日付

    var url: String { "https://www.youtube.com/watch?v=\(id)" }
    var thumbnailURL: URL? { URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg") }

    /// まだ保存できない理由（公開前・配信中・メンバー限定）。保存できるなら nil
    var blockedReason: String? {
        switch liveStatus {
        case "is_upcoming": return "公開前"
        case "is_live", "post_live": return "配信中"
        default: break
        }
        switch availability {
        case "subscriber_only", "premium_only": return "メンバー限定"
        case "needs_auth", "private": return "見られません"
        default: return nil
        }
    }

    /// 「2026/12/23 ごろ ・ 3:29 ・ 16.5万回」
    var detail: String {
        var parts: [String] = []
        if let d = date, d.count == 8 { parts.append("\(d.prefix(4))/\(d.dropFirst(4).prefix(2))/\(d.suffix(2)) ごろ") }
        if let s = duration { parts.append(SearchResult.formatDuration(s)) }
        if let v = viewCount { parts.append(SearchResult.formatViews(v)) }
        return parts.joined(separator: " ・ ")
    }

    /// yt-dlp の --print の 1 行「ITEM\t…」から
    init?(line: Substring) {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 8, f[0] == "ITEM", !f[1].isEmpty else { return nil }
        func text(_ s: String) -> String? { s.isEmpty || s == "NA" ? nil : s }
        id = f[1]
        title = text(f[2]) ?? f[1]
        // 秒数・再生数は「400.0」のような小数で来ることもある
        duration = Double(f[3]).map { Int($0) }
        viewCount = Double(f[4]).map { Int($0) }
        liveStatus = text(f[5])
        availability = text(f[6])
        date = text(f[7])
    }
}

/// 登録したチャンネル
struct FavoriteChannel: Codable, Identifiable, Equatable {
    let id: String                     // チャンネル ID（UC…）
    var name: String
    var folder: String?                // 保存先のフォルダ名（フォルダから登録したとき）
    var latest: [ChannelVideo] = []    // 前回の確認で取れた一覧（新しい順）
    var seen: Set<String> = []         // 一度でも一覧に出た動画。ここに無いものが次の確認で「新着」になる
    var pending: Set<String> = []      // 新着のうち、まだ保存も見送りもしていないもの
    var lastChecked: Date?

    var url: String { "https://www.youtube.com/channel/\(id)" }
    var newVideos: [ChannelVideo] { latest.filter { pending.contains($0.id) } }

    /// 登録したときの一覧を取り込む。
    /// 保存先に曲があるチャンネルは、保存済みのいちばん新しい曲より後に出たものを新着にする。
    /// 曲が無ければ、いま出ている動画はすべて「見た」ことにして、これ以降のものを新着にする
    mutating func start(with fetched: [ChannelVideo], saved: Set<String>) {
        let ready = fetched.filter { $0.blockedReason == nil }
        let newest = ready.firstIndex { saved.contains($0.id) } ?? 0
        pending = Set(ready[..<newest].map(\.id))
        seen = Set(ready.map(\.id))
        latest = fetched
        lastChecked = Date()
    }

    /// 確認で取れた一覧を取り込む。
    /// 新着 = まだ見ていない動画のうち、見たことのある動画より上（新しい側）にあるもの。
    /// 下にあるものは、一覧を長く取ったために出てきた昔の動画なので新着にしない。
    mutating func merge(_ fetched: [ChannelVideo], saved: Set<String>) {
        let ready = fetched.filter { $0.blockedReason == nil }   // 公開前・配信中は、見られるようになってから新着にする
        let lastSeen = ready.lastIndex { seen.contains($0.id) } ?? ready.endIndex
        for v in ready[..<lastSeen] where !seen.contains(v.id) && !saved.contains(v.id) { pending.insert(v.id) }
        seen.formUnion(ready.map(\.id))
        // まだ保存していない新着は、一覧から押し出されても残す
        let ids = Set(fetched.map(\.id))
        latest = fetched + latest.filter { pending.contains($0.id) && !ids.contains($0.id) }
        lastChecked = Date()
    }
}

/// お気に入りチャンネルの登録と、新着の確認。ファイル（favorites.json）に覚えておく
@Observable
final class FavoritesModel {
    private struct Store: Codable {
        var channels: [FavoriteChannel] = []
        var saved: Set<String> = []    // このアプリで保存した動画の ID（URL や検索から保存したものも含む）
    }

    private(set) var channels: [FavoriteChannel] = []
    private(set) var saved: Set<String> = []
    private(set) var checking: String?           // 確認中のチャンネル名
    private(set) var adding: String?             // 登録中のチャンネル名
    private(set) var folders: [String] = []      // 保存先にあるチャンネル名のフォルダ
    var addError: String?
    private(set) var errors: [String: String] = [:]   // 確認できなかったチャンネル → 理由

    @ObservationIgnored private let queue = DispatchQueue(label: "com.ictcacao.CacaoTuneLibrary.favorites")
    @ObservationIgnored private let file: URL

    var isChecking: Bool { checking != nil }

    /// 動作確認用: 環境変数で登録の置き場所を差し替える（本物の登録を触らずに試すため）
    static var testFile: String? {
        ProcessInfo.processInfo.environment["CACAOTUNELIBRARY_FAVORITES"].flatMap { $0.isEmpty ? nil : $0 }
    }

    init() {
        file = Self.testFile.map { URL(fileURLWithPath: $0) }
            ?? Tools.appToolsDir.deletingLastPathComponent().appendingPathComponent("favorites.json")
        guard let data = try? Data(contentsOf: file) else { return }
        if let s = try? JSONDecoder().decode(Store.self, from: data) {
            channels = s.channels
            saved = s.saved
        } else {
            // 読めないファイルは上書きせずに残しておく
            let stamp = Int(Date().timeIntervalSince1970)
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("broken-\(stamp)"))
        }
    }

    private func store() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Store(channels: channels, saved: saved)).write(to: file, options: .atomic)
        } catch {
            addError = "お気に入りを書き込めません: \(error.localizedDescription)"
        }
    }

    // MARK: 登録

    func contains(_ channelID: String?) -> Bool {
        channelID.map { id in channels.contains { $0.id == id } } ?? false
    }

    /// 保存先にあるチャンネル名のフォルダのうち、まだ登録していないもの
    var unregisteredFolders: [String] {
        let names = Set(channels.flatMap { [$0.folder, ChannelSorter.folderName(for: $0.name)].compactMap { $0 } })
        return folders.filter { !names.contains($0) }
    }

    /// 保存先のフォルダを読み直す
    func refreshFolders(root: URL) {
        DispatchQueue.global().async {
            let names = ChannelFolders.names(in: root)
            DispatchQueue.main.async { self.folders = names }
        }
    }

    /// 入力（チャンネルの URL・@ハンドル・動画の URL・チャンネル ID）から登録する
    func add(_ input: String, root: URL, ytdlp: URL, onDone: ((String?) -> Void)? = nil) {
        guard adding == nil else { return }
        addError = nil
        guard let target = ChannelFetcher.target(from: input) else {
            addError = "チャンネルの URL か @ハンドル、またはそのチャンネルの動画の URL を入れてください"
            onDone?(nil)
            return
        }
        adding = "チャンネル"
        Task { @MainActor in
            do {
                let (id, name) = try await background { try ChannelFetcher.resolve(target, ytdlp: ytdlp) }
                if let c = channels.first(where: { $0.id == id }) {
                    addError = "「\(c.name)」はもう登録してあります"
                } else {
                    try await register(id: id, name: name, folder: nil, root: root, savedIDs: nil, ytdlp: ytdlp)
                }
                adding = nil
                onDone?(id)
            } catch {
                addError = Self.message(error)
                adding = nil
                onDone?(nil)
            }
        }
    }

    /// 保存先のフォルダ（チャンネル名）から登録する。チャンネルは、中の曲の動画 ID から調べる
    func add(folders names: [String], root: URL, ytdlp: URL, onDone: (() -> Void)? = nil) {
        guard adding == nil, let first = names.first else { return }
        addError = nil
        adding = first
        Task { @MainActor in
            var failures: [String] = []
            for name in names {
                adding = name
                do {
                    let ids = await ChannelFolders.videoIDs(in: root.appendingPathComponent(name, isDirectory: true))
                    let found = try await background { try ChannelFetcher.resolve(folder: name, videoIDs: ids, ytdlp: ytdlp) }
                    if let i = channels.firstIndex(where: { $0.id == found.id }) {
                        channels[i].folder = name      // 名前の変わったチャンネル。登録はしてあるので、フォルダだけ結び付ける
                        store()
                    } else {
                        try await register(id: found.id, name: found.name, folder: name, root: root, savedIDs: ids, ytdlp: ytdlp)
                    }
                } catch {
                    failures.append("\(name)（\(Self.message(error))）")
                }
            }
            adding = nil
            if !failures.isEmpty { addError = "登録できませんでした: " + failures.joined(separator: "、") }
            onDone?()
        }
    }

    @MainActor
    private func register(id: String, name: String?, folder: String?, root: URL, savedIDs: [String]?, ytdlp: URL) async throws {
        var r = try await background { try ChannelFetcher.latest(channelID: id, count: ChannelFetcher.pageSize, ytdlp: ytdlp) }
        var c = FavoriteChannel(id: id, name: name ?? r.name ?? id, folder: folder)
        var ids = Set(savedIDs ?? [])
        if savedIDs == nil {
            ids = Set(await ChannelFolders.videoIDs(in: root.appendingPathComponent(ChannelSorter.folderName(for: c.name), isDirectory: true)))
        }
        // 保存した曲が最新 30 本に無ければ、もっと前まで見て、どこまで保存したかを探す
        if !ids.isEmpty, r.videos.count >= ChannelFetcher.pageSize, !r.videos.contains(where: { ids.contains($0.id) }) {
            r = try await background { try ChannelFetcher.latest(channelID: id, count: ChannelFetcher.maxCount, ytdlp: ytdlp) }
        }
        guard !contains(id) else { return }
        c.start(with: r.videos, saved: ids.union(saved))
        saved.formUnion(ids)
        channels.append(c)
        channels.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        store()
    }

    private static func message(_ e: Error) -> String { (e as? ChannelFetcher.Failure)?.message ?? e.localizedDescription }

    /// yt-dlp を待つ仕事は専用の列で 1 つずつ動かす
    private func background<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { k in
            queue.async { k.resume(with: Result { try work() }) }
        }
    }

    func remove(_ id: String) {
        channels.removeAll { $0.id == id }
        errors[id] = nil
        store()
    }

    // MARK: 新着

    /// すべて（または 1 つ）のチャンネルの新着を確認する。保存はしない
    func check(only id: String? = nil, ytdlp: URL) {
        let targets = channels.filter { id == nil || $0.id == id }
        guard !isChecking, let first = targets.first else { return }
        checking = first.name
        queue.async {
            for c in targets {
                DispatchQueue.main.async { self.checking = c.name }
                let r = Result { try ChannelFetcher.latest(for: c, ytdlp: ytdlp) }
                DispatchQueue.main.async {
                    guard let i = self.channels.firstIndex(where: { $0.id == c.id }) else { return }   // 確認中に外された
                    switch r {
                    case .success(let videos):
                        self.errors[c.id] = nil
                        self.channels[i].merge(videos, saved: self.saved)
                    case .failure(let e):
                        self.errors[c.id] = Self.message(e)
                    }
                }
            }
            DispatchQueue.main.async {
                self.checking = nil
                self.store()
            }
        }
    }

    /// 保存できた動画を新着から外す（失敗・中止したものは新着のまま残る）
    func markSaved(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        saved.formUnion(ids)
        for i in channels.indices { channels[i].pending.subtract(ids) }
        store()
    }

    /// 保存しないで新着から外す
    func skip(_ ids: [String]) {
        for i in channels.indices { channels[i].pending.subtract(ids) }
        store()
    }
}

/// yt-dlp でチャンネルを調べる（時間がかかるのでメインスレッドでは呼ばない）
enum ChannelFetcher {
    struct Failure: Error { let message: String }

    enum Target: Equatable {
        case id(String)         // UC…
        case channel(String)    // チャンネルのページの URL
        case content(String)    // 動画・再生リストの URL（そこからチャンネルを調べる）
    }

    static let pageSize = 30
    static let maxCount = 200

    private static func isChannelID(_ s: String) -> Bool {
        s.range(of: #"^UC[A-Za-z0-9_-]{22}$"#, options: .regularExpression) != nil
    }

    /// Process は引数の日本語を NFD に分けてしまうので、ハンドルなどは NFC の %xx にして渡す
    private static func encode(_ s: String) -> String {
        let plain = (s.removingPercentEncoding ?? s).precomposedStringWithCanonicalMapping
        return plain.addingPercentEncoding(withAllowedCharacters: .alphanumerics.intersection(.init(charactersIn: "\u{0}"..."\u{7f}")).union(.init(charactersIn: "@-_."))) ?? plain
    }

    static func target(from input: String) -> Target? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if isChannelID(s) { return .id(s) }
        if s.hasPrefix("@"), s.count > 1, !s.contains(where: { $0.isWhitespace || $0 == "/" }) {
            return .channel("https://www.youtube.com/" + encode(s))
        }
        guard let u = AppModel.extractURLs(from: s).first, let c = URLComponents(string: u), let host = c.host?.lowercased() else { return nil }
        if host == "youtu.be" { return .content(u) }
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else { return nil }
        let path = c.path.split(separator: "/").map(String.init)
        guard let head = path.first else { return nil }
        if head.hasPrefix("@"), head.count > 1 { return .channel("https://www.youtube.com/" + encode(head)) }
        if head == "channel", path.count > 1, isChannelID(path[1]) { return .id(path[1]) }
        if ["c", "user"].contains(head), path.count > 1 { return .channel("https://www.youtube.com/\(head)/" + encode(path[1])) }
        if ["watch", "playlist", "shorts", "live"].contains(head) { return .content(u) }
        return nil
    }

    private static let common = ["--no-update", "--no-warnings", "--no-colors", "--flat-playlist", "--skip-download"]

    private static func run(_ ytdlp: URL, _ args: [String]) throws -> [Substring] {
        let r = Tools.run(ytdlp, common + args, timeout: 60)
        let lines = r.output.split(separator: "\n")
        guard r.status == 0 else {
            let raw = lines.last(where: { $0.hasPrefix("ERROR:") }).map(String.init) ?? "確認できませんでした（時間切れ）"
            throw Failure(message: raw.contains("does not have a videos tab") ? noVideosTab
                          : raw.contains("404") ? "チャンネルが見つかりません" : Downloader.humanize(raw))
        }
        return lines
    }
    private static let noVideosTab = "動画がありません"

    /// チャンネル ID と名前を調べる
    static func resolve(_ target: Target, ytdlp: URL) throws -> (id: String, name: String?) {
        let args: [String]
        switch target {
        case .id(let id): return (id, nil)
        case .channel(let u): args = ["-I", "1", "--print", "playlist:CH\t%(channel_id|)s\t%(channel,uploader|)s", "--", u]
        case .content(let u): args = ["-I", "1", "--no-playlist", "--print", "CH\t%(channel_id,playlist_channel_id|)s\t%(channel,uploader|)s", "--", u]
        }
        for line in try run(ytdlp, args) {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if f.count >= 3, f[0] == "CH", isChannelID(f[1]) { return (f[1], f[2].isEmpty ? nil : f[2]) }
        }
        throw Failure(message: "チャンネルが見つかりません")
    }

    /// フォルダの中の曲から、そのチャンネルを調べる。消えた動画もあるので 5 曲まで試し、名前の合うものを優先する
    static func resolve(folder: String, videoIDs: [String], ytdlp: URL) throws -> (id: String, name: String?) {
        guard !videoIDs.isEmpty else { throw Failure(message: "曲から動画の URL が分かりません") }
        var other: (id: String, name: String?)?
        var last: Error?
        for v in videoIDs.suffix(5) {
            do {
                let r = try resolve(.content("https://www.youtube.com/watch?v=\(v)"), ytdlp: ytdlp)
                if let n = r.name, ChannelSorter.folderName(for: n) == folder { return r }
                other = other ?? r      // チャンネル名が変わった場合など
            } catch { last = error }
        }
        if let other { return other }
        throw last ?? Failure(message: "チャンネルが見つかりません")
    }

    /// 最新の動画を新しい順に `count` 本まで
    static func latest(channelID id: String, count: Int, ytdlp: URL) throws -> (name: String?, videos: [ChannelVideo]) {
        // ふつうに取ると題名が英語に自動翻訳され、日本語（lang=ja）で取ると日付と再生数が読めない。
        // 両方を同時に取り、題名だけ日本語のほうを使う（取れなければ元のまま）
        var titles: [String: String] = [:]
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            let lines = try? run(ytdlp, ["-I", "1:\(count)", "--extractor-args", "youtube:lang=ja", "--print", "T\t%(id)s\t%(title)s",
                                         "--", "https://www.youtube.com/channel/\(id)/videos"])
            for l in lines ?? [] {
                let f = l.split(separator: "\t", maxSplits: 2).map(String.init)
                if f.count == 3, f[0] == "T", f[2] != "NA" { titles[f[1]] = f[2] }
            }
        }
        defer { group.wait() }
        let args = [
            "-I", "1:\(count)",
            "--extractor-args", "youtubetab:approximate_date",
            "--print", "playlist:CH\t%(channel,uploader|)s",
            "--print", "ITEM\t%(id)s\t%(title)s\t%(duration|)s\t%(view_count|)s\t%(live_status|)s\t%(availability|)s\t%(upload_date|)s",
            "--",
        ]
        let lines: [Substring]
        do {
            lines = try run(ytdlp, args + ["https://www.youtube.com/channel/\(id)/videos"])   // 「動画」タブ（ショートは入らない）
        } catch let e as Failure where e.message == noVideosTab {
            // ショートや配信だけのチャンネルは「動画」タブが無いので、アップロードの再生リスト（UU…）を見る。
            // YouTube Music の自動生成チャンネル（Topic）にはそれも無く、最新の一覧を取る方法がない
            do { lines = try run(ytdlp, args + ["https://www.youtube.com/playlist?list=UU\(id.dropFirst(2))"]) }
            catch let e as Failure where e.message.contains("does not exist") {
                throw Failure(message: "最新の動画の一覧がないチャンネルです（YouTube Music の自動生成チャンネルなど）")
            }
        }
        let name = lines.first(where: { $0.hasPrefix("CH\t") }).map { String($0.dropFirst(3)) }
        group.wait()
        let videos = lines.compactMap(ChannelVideo.init(line:)).map { v in
            var v = v
            if let t = titles[v.id] { v.title = t }
            return v
        }
        return (name.flatMap { $0.isEmpty ? nil : $0 }, videos)
    }

    /// 前回からの続きが分かるところまで取る（久しぶりで 30 本では届かないときだけ多めに取り直す）
    static func latest(for c: FavoriteChannel, ytdlp: URL) throws -> [ChannelVideo] {
        let v = try latest(channelID: c.id, count: pageSize, ytdlp: ytdlp).videos
        if v.count < pageSize || c.seen.isEmpty || v.contains(where: { c.seen.contains($0.id) }) { return v }
        return try latest(channelID: c.id, count: maxCount, ytdlp: ytdlp).videos
    }
}
