import Foundation
import AppKit
import Observation

/// USB にコピーする 1 曲
@Observable
final class UsbSong: Identifiable {
    enum State: Equatable {
        case new, update, same, clash, copying, done
        case failed(String)
    }
    let id: String                     // 索引のキー（チャンネル/ファイル名）
    let url: URL
    let channel: String
    let fileBase: String               // ファイル名（拡張子・動画 ID なし）
    let mtime: Double
    let size: Int64
    let targetDir: String              // USB のフォルダ名（直下なら空）
    let targetName: String             // USB でのファイル名
    let fixes: [String]                // 直す文字の説明
    let remaining: [String]            // 直せずに残る文字
    let pickKey: String                // 選択を覚えるためのキー（動画 ID があれば、名前を変えても同じ曲とわかる）
    var picked: Bool
    var state: State = .new

    var targetPath: String { targetDir.isEmpty ? targetName : targetDir + "/" + targetName }
    var targetKey: String { UsbModel.key(targetPath) }

    init(found f: LibraryIndex.Found, size: Int64, tags: [String: String]?, titleFromName: Bool, unpicked: Set<String>) {
        id = f.key
        url = f.url
        channel = f.channel
        mtime = f.mtime
        self.size = size
        let full = f.url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
        let (base, suffix) = RenameItem.splitID(full)
        fileBase = base
        targetDir = f.channel.isEmpty ? "" : CarText.fileName(f.channel)
        targetName = CarText.fileName(full) + "." + f.url.pathExtension.lowercased()
        // ファイル名の「カ＋゛」は HFS+ のディスクではいつものことなので、まとめた後の文字だけを見る。タグは中身どおりに見る
        var texts = [full, f.channel.precomposedStringWithCanonicalMapping]
        for k in [TagField.title, .artist, .album, .album_artist, .genre] where !(titleFromName && k == .title) {
            if let v = tags?[k.rawValue] { texts.append(v) }
        }
        var fx: [String] = [], rm: [String] = []
        for t in texts {
            for d in CarText.describe(t) where !fx.contains(d) { fx.append(d) }
            for r in CarText.remaining(t) where !rm.contains(r) { rm.append(r) }
        }
        fixes = fx
        remaining = rm
        pickKey = suffix.isEmpty ? f.key : suffix.trimmingCharacters(in: .whitespaces)
        picked = !unpicked.contains(pickKey)
    }
}

/// USB に入っている 1 曲
@Observable
final class UsbFile: Identifiable {
    let id: String                     // USB の中での場所
    let url: URL
    let dir: String
    let name: String
    let size: Int64
    let mtime: Double
    var inLibrary = false              // 保存先にも同じ曲があるか
    var checked = false
    init(id: String, url: URL, dir: String, name: String, size: Int64, mtime: Double) {
        self.id = id; self.url = url; self.dir = dir; self.name = name; self.size = size; self.mtime = mtime
    }
}

/// 保存先の曲を、車のナビで化けない名前とタグにして USB にコピーする。USB の掃除もする。
/// 保存先（棚）の曲は読むだけで、変えない
@Observable
final class UsbModel {
    struct Volume: Identifiable, Hashable {
        let url: URL
        let name: String
        let format: String
        let free: Int64
        var id: String { url.path }
    }
    enum Mode: String, CaseIterable, Identifiable {
        case replaceAll, addNew
        var id: String { rawValue }
        var label: String { self == .replaceAll ? "全部消して入れ直す" : "増えた曲だけ足す" }
    }

    let folder: URL
    let ffmpeg: URL?
    private(set) var volumes: [Volume] = []
    var volumeID = "" { didSet { if volumeID != oldValue { scan() } } }

    private(set) var songs: [UsbSong] = []
    private(set) var files: [UsbFile] = []     // USB の中の曲
    private(set) var otherFiles = 0            // USB の中の、曲ではないファイル（触らない）
    private(set) var channels: [String] = []
    private(set) var scanning = false
    private(set) var reading = 0               // タグを読む残り
    private(set) var folderMissing = false
    private(set) var working: String?          // コピー中・削除中の見出し
    private(set) var progress: (done: Int, total: Int) = (0, 0)
    private(set) var result: String?
    private(set) var failures: [String] = []
    private(set) var ejected = false

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var cancel = CancelFlag()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
        func set() { lock.lock(); on = true; lock.unlock() }
    }

    init(folder: URL, ffmpeg: URL?) {
        self.folder = folder
        self.ffmpeg = ffmpeg
        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.refreshVolumes() })
        }
        refreshVolumes()
    }
    deinit { for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o) } }

    var volume: Volume? { volumes.first { $0.id == volumeID } }
    var isBusy: Bool { scanning || working != nil }
    var titleFromName: Bool { UserDefaults.standard.bool(forKey: Prefs.usbTitleFromName) }

    static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }

    // MARK: USB を探す

    /// 取り外せるディスクだけを出す（外付けの HDD / SSD は出さない。間違って消さないため）
    static func findVolumes() -> [Volume] {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsReadOnlyKey, .volumeAvailableCapacityKey, .volumeLocalizedFormatDescriptionKey]
        // 動作確認用: ディスクイメージなどを USB とみなす
        let test = ProcessInfo.processInfo.environment["CACAOTUNELIBRARY_USB_VOLUME"]
        return (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]) ?? []).compactMap { u in
            guard let v = try? u.resourceValues(forKeys: keys), v.volumeIsReadOnly != true, u.path != "/" else { return nil }
            if let test { guard u.path == test else { return nil } } else { guard v.volumeIsRemovable == true, v.volumeIsInternal != true else { return nil } }
            return Volume(url: u, name: v.volumeName ?? u.lastPathComponent, format: v.volumeLocalizedFormatDescription ?? "", free: Int64(v.volumeAvailableCapacity ?? 0))
        }
    }

    func refreshVolumes() {
        volumes = Self.findVolumes()
        if volume == nil {
            volumeID = volumes.count == 1 ? volumes[0].id : ""
        }
    }

    // MARK: 選択を覚える（外した曲だけを覚える。新しい曲は選ばれた状態で出る）

    private static var pickFile: URL { AppSupport.dir.appendingPathComponent("usb-unpicked.json") }
    private static func loadUnpicked() -> Set<String> {
        guard let d = try? Data(contentsOf: pickFile) else { return [] }
        return (try? JSONDecoder().decode(Set<String>.self, from: d)) ?? []
    }
    func pick(_ list: [UsbSong], _ on: Bool) {
        guard working == nil else { return }
        var set = Self.loadUnpicked()
        for s in list {
            s.picked = on
            if on { set.remove(s.pickKey) } else { set.insert(s.pickKey) }
        }
        try? FileManager.default.createDirectory(at: AppSupport.dir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(set).write(to: Self.pickFile, options: .atomic)
    }

    // MARK: 調べる

    private struct Listing { var files: [UsbFile] = []; var others = 0 }

    /// USB の中の曲を集める（隠しファイルは見ない）
    private static func list(_ root: URL) -> Listing {
        var l = Listing()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return l }
        let base = root.standardizedFileURL.pathComponents.count
        for case let u as URL in e {
            guard let v = try? u.resourceValues(forKeys: keys), v.isRegularFile == true else { continue }
            guard ["m4a", "mp3"].contains(u.pathExtension.lowercased()) else { l.others += 1; continue }
            let parts = u.standardizedFileURL.pathComponents.dropFirst(base).map(\.precomposedStringWithCanonicalMapping)
            l.files.append(UsbFile(id: parts.joined(separator: "/"), url: u, dir: parts.dropLast().joined(separator: "/"), name: parts.last ?? "",
                                   size: Int64(v.fileSize ?? 0), mtime: v.contentModificationDate?.timeIntervalSince1970 ?? 0))
        }
        l.files.sort { $0.dir != $1.dir ? $0.dir.localizedStandardCompare($1.dir) == .orderedAscending : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return l
    }

    /// 保存先と USB を見比べる
    func scan() {
        guard working == nil else { return }
        generation += 1
        let gen = generation
        scanning = true
        reading = 0
        ejected = false
        let index = LibraryIndex.shared(for: folder)
        let root = volume?.url
        let titleFromName = titleFromName
        DispatchQueue.global(qos: .userInitiated).async { [ffmpeg] in
            let found = index.sync()
            // まだタグを読んでいない曲だけ読む（化ける文字がタグの中にだけあることもある）
            if let ffmpeg, let found {
                let todo = found.filter { index.entry($0.key)?.tags == nil }
                DispatchQueue.main.async { if gen == self.generation { self.reading = todo.count } }
                let q = OperationQueue()
                q.maxConcurrentOperationCount = 4
                for f in todo {
                    q.addOperation {
                        if case .success(let t) = TagModel.readTags(f.url, ffmpeg: ffmpeg) { index.setTags(TagModel.plain(t), for: f.key) }
                        DispatchQueue.main.async { if gen == self.generation { self.reading -= 1 } }
                    }
                }
                q.waitUntilAllOperationsAreFinished()
                index.save()
            }
            let unpicked = Self.loadUnpicked()
            var songs: [UsbSong] = (found ?? []).map { (f: LibraryIndex.Found) -> UsbSong in
                let bytes: Int = (try? f.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                return UsbSong(found: f, size: Int64(bytes), tags: index.entry(f.key)?.tags, titleFromName: titleFromName, unpicked: unpicked)
            }
            songs.sort { (a: UsbSong, b: UsbSong) -> Bool in
                if a.channel != b.channel { return a.channel.localizedStandardCompare(b.channel) == .orderedAscending }
                return a.fileBase.localizedStandardCompare(b.fileBase) == .orderedAscending
            }
            let l = root.map(Self.list) ?? Listing()
            Self.compare(songs, l.files)
            var ch: [String] = []
            for s in songs where ch.last != s.channel { ch.append(s.channel) }
            DispatchQueue.main.async { [songs, ch] in
                guard gen == self.generation else { return }
                self.songs = songs
                self.channels = ch
                self.files = l.files
                self.otherFiles = l.others
                self.folderMissing = found == nil
                self.scanning = false
                let v = Self.findVolumes()
                if v != self.volumes { self.volumes = v }
            }
        }
    }

    /// USB に同じ名前があれば「コピー済み」。棚の曲のほうが新しければ「更新」
    private static func compare(_ songs: [UsbSong], _ files: [UsbFile]) {
        let onUsb = Dictionary(files.map { (key($0.id), $0) }, uniquingKeysWith: { a, _ in a })
        var count: [String: Int] = [:]
        for s in songs { count[s.targetKey, default: 0] += 1 }
        for s in songs {
            if count[s.targetKey]! > 1 { s.state = .clash; continue }
            guard let f = onUsb[s.targetKey], f.size > 0 else { s.state = .new; continue }
            s.state = s.mtime > f.mtime + 3 ? .update : .same       // FAT の時刻は 2 秒刻み
        }
        let keys = Set(songs.map(\.targetKey))
        for f in files { f.inLibrary = keys.contains(key(f.id)) }
    }

    // MARK: 集計

    /// 選んだ曲のうち、コピーするもの
    func jobs(_ mode: Mode) -> [UsbSong] {
        songs.filter { s in
            guard s.picked, s.state != .clash else { return false }
            return mode == .replaceAll || s.state != .same
        }
    }
    var filesSize: Int64 { files.reduce(0) { $0 + $1.size } }
    var onlyOnUsb: Int { files.filter { !$0.inLibrary }.count }

    /// コピーを始められない理由
    func problem(_ mode: Mode) -> String? {
        guard let v = volume else { return "USB メモリをつないでください" }
        if ffmpeg == nil { return "ffmpeg が見つかりません（設定で「道具を用意する」を押してください）" }
        if folderMissing { return "保存先が見つかりません（ディスクを確認してください）" }
        let j = jobs(mode)
        if j.isEmpty { return "コピーする曲がありません" }
        let need = Int64(Double(j.reduce(0) { $0 + $1.size }) * 1.02) + 20_000_000
        let free = v.free + (mode == .replaceAll ? filesSize : 0)
        if need > free { return "USB の空きが足りません（必要 \(Self.bytes(need))・空き \(Self.bytes(free))）" }
        return nil
    }

    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    // MARK: コピー

    func start(_ mode: Mode) {
        guard !isBusy, problem(mode) == nil, let root = volume?.url, let ffmpeg else { return }
        let jobs = jobs(mode)
        let old = mode == .replaceAll ? files : []
        begin(old.isEmpty ? "コピー中" : "USB の曲を削除中", total: old.isEmpty ? jobs.count : old.count)
        let flag = cancel, titleFromName = titleFromName
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "USB へのコピー")
        DispatchQueue.global(qos: .userInitiated).async {
            var fails: [String] = []
            // 消す前に、元の曲が読めることを確かめる（ディスクが外れていたら何も消さない）
            let missing = jobs.filter { !FileManager.default.isReadableFile(atPath: $0.url.path) }
            if !missing.isEmpty {
                self.finish("元の曲を \(missing.count) 曲読めないため、何もせずに止めました", missing.map(\.fileBase), activity)
                return
            }
            if !old.isEmpty {
                fails += self.remove(old, root: root, flag: flag)
                if flag.isOn || !fails.isEmpty {
                    self.finish(flag.isOn ? "中止しました（コピーはしていません）" : "消せない曲があったので、コピーせずに止めました", fails, activity)
                    return
                }
                DispatchQueue.main.async { self.working = "コピー中"; self.progress = (0, jobs.count) }
            }
            Self.removeLeftovers(root, dirs: Set(jobs.map(\.targetDir)))
            let lock = NSLock()
            var ok = 0
            let q = OperationQueue()
            q.maxConcurrentOperationCount = 3
            for s in jobs {
                q.addOperation {
                    if flag.isOn { return }
                    DispatchQueue.main.async { s.state = .copying }
                    let e = Self.copy(s.url, title: titleFromName ? s.fileBase : nil, to: root.path, dir: s.targetDir, name: s.targetName, ffmpeg: ffmpeg)
                    lock.lock()
                    if let e { fails.append("\(s.fileBase): \(e)") } else { ok += 1 }
                    lock.unlock()
                    DispatchQueue.main.async {
                        s.state = e.map { .failed($0) } ?? .done
                        self.progress.done += 1
                    }
                }
            }
            q.waitUntilAllOperationsAreFinished()
            sync()
            let head = flag.isOn ? "中止しました（\(ok) 曲はコピー済み）" : "\(ok) 曲をコピーして、書き込んだ中身を確かめました"
            self.finish(fails.isEmpty ? head : head + "・\(fails.count) 曲は失敗", fails, activity)
        }
    }

    func stop() { cancel.set() }

    private func begin(_ label: String, total: Int) {
        cancel = CancelFlag()
        working = label
        progress = (0, total)
        result = nil
        failures = []
    }

    private func finish(_ text: String, _ fails: [String], _ activity: NSObjectProtocol?) {
        DispatchQueue.main.async {
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            self.working = nil
            self.result = text
            self.failures = fails
            self.scan()
        }
    }

    /// 1 曲を Mac の中で直してから USB に書く。戻り値は失敗の理由（成功なら nil）
    static func copy(_ src: URL, title: String?, to root: String, dir: String, name: String, ffmpeg: URL) -> String? {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("cacaousb-\(UUID().uuidString).\(src.pathExtension.lowercased())")
        defer { try? fm.removeItem(at: tmp) }
        // 中身だけ写す（Finder のアイコンなどを写すと、USB に ._ で始まるファイルができて、ナビに余計な曲として出る）
        guard copyfile(src.path, tmp.path, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else { return "元の曲を読めません（\(reason())）" }
        let raw: [String: String]
        switch TagModel.readRawTags(tmp, ffmpeg: ffmpeg) {
        case .success(let t): raw = t
        case .failure(let e): return e.localizedDescription
        }
        let tags = TagModel.fields(from: raw)
        var fields: [(TagField, String)] = []
        for f in TagField.allCases {
            let old = tags[f]
            let new = f == .title ? (title ?? old).map(CarText.clean) : old.map(CarText.clean)
            if let new, !CarText.same(new, old ?? "") { fields.append((f, new)) }
        }
        if !fields.isEmpty || raw.values.contains(where: { !CarText.same($0, $0.precomposedStringWithCanonicalMapping) }) {
            if let e = TagModel.writeTags(tmp, fields: fields, ffmpeg: ffmpeg) { return e }
        }
        // USB への書き込みは POSIX で行う。Foundation は名前を「カ＋゛」に分けてから渡すので使わない
        guard FileManager.default.isWritableFile(atPath: root) else { return "USB に書き込めません" }
        let folder = dir.isEmpty ? root : root + "/" + dir
        if mkdir(folder, 0o755) != 0, errno != EEXIST { return "フォルダを作れません（\(reason())）" }
        let part = folder + "/" + partPrefix + UUID().uuidString + ".part"
        if let e = write(tmp.path, part) { unlink(part); return e }
        guard rename(part, folder + "/" + name) == 0 else { let e = reason(); unlink(part); return "名前を付けられません（\(e)）" }
        return nil
    }

    private static let partPrefix = ".cacaousb-"
    private static func reason() -> String { String(cString: strerror(errno)) }

    /// 書いてから、キャッシュを通さずに読み直して同じか確かめる
    private static func write(_ src: String, _ dst: String) -> String? {
        let n = 1 << 20
        let a = open(src, O_RDONLY)
        guard a >= 0 else { return "一時ファイルを開けません（\(reason())）" }
        defer { close(a) }
        let b = open(dst, O_RDWR | O_CREAT | O_EXCL, 0o644)
        guard b >= 0 else { return "USB にファイルを作れません（\(reason())）" }
        defer { close(b) }
        var buf = [UInt8](repeating: 0, count: n), back = [UInt8](repeating: 0, count: n)
        func fill(_ fd: Int32, _ into: inout [UInt8]) -> Int {
            var got = 0
            while got < n {
                let r = into.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, n - got) }
                if r < 0 { return -1 }
                if r == 0 { break }
                got += r
            }
            return got
        }
        while true {
            let r = fill(a, &buf)
            if r < 0 { return "読み込みに失敗（\(reason())）" }
            if r == 0 { break }
            var off = 0
            while off < r {
                let w = buf.withUnsafeBytes { Darwin.write(b, $0.baseAddress! + off, r - off) }
                if w <= 0 { return "書き込みに失敗（\(reason())）" }
                off += w
            }
        }
        guard fsync(b) == 0 else { return "書き込みに失敗（\(reason())）" }
        _ = fcntl(b, F_NOCACHE, 1)
        lseek(a, 0, SEEK_SET)
        lseek(b, 0, SEEK_SET)
        while true {
            let x = fill(a, &buf), y = fill(b, &back)
            if x < 0 || x != y || buf[..<x] != back[..<x] { return "書き込んだ中身が元と違います" }
            if x == 0 { return nil }
        }
    }

    /// 前に途中で終わったときの書きかけを消す
    private static func removeLeftovers(_ root: URL, dirs: Set<String>) {
        for d in dirs {
            let u = d.isEmpty ? root : root.appendingPathComponent(d, isDirectory: true)
            for n in (try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? [] where n.hasPrefix(partPrefix) && n.hasSuffix(".part") {
                try? FileManager.default.removeItem(at: u.appendingPathComponent(n))
            }
        }
    }

    // MARK: 掃除

    /// USB の曲を消す。空になったフォルダも消す。曲ではないファイルには触らない
    func delete(_ list: [UsbFile]) {
        guard !isBusy, let root = volume?.url, !list.isEmpty else { return }
        begin("USB の曲を削除中", total: list.count)
        let flag = cancel
        DispatchQueue.global(qos: .userInitiated).async {
            let fails = self.remove(list, root: root, flag: flag)
            sync()
            let left = list.filter { FileManager.default.fileExists(atPath: $0.url.path) }.count
            self.finish((flag.isOn ? "中止しました。" : "") + "USB から \(list.count - left) 曲を消しました" + (fails.isEmpty ? "" : "・\(fails.count) 曲は失敗"), fails, nil)
        }
    }

    private func remove(_ list: [UsbFile], root: URL, flag: CancelFlag) -> [String] {
        // 念のため、いまも取り外せるディスクで、棚とは別の場所であることを確かめてから消す
        let r = root.standardizedFileURL.path + "/"
        guard Self.findVolumes().contains(where: { $0.url.path == root.path }), !(folder.standardizedFileURL.path + "/").hasPrefix(r) else {
            return ["USB メモリが見つからないか、保存先が USB の中にあるため、消しませんでした"]
        }
        let fm = FileManager.default
        var fails: [String] = []
        var dirs = Set<String>()
        for f in list {
            if flag.isOn { break }
            let p = f.url.standardizedFileURL
            if p.path.hasPrefix(r) {
                if let e = Self.erase(p.path, unlink) { fails.append("\(f.name): \(e)") } else { dirs.insert(p.deletingLastPathComponent().path) }
            }
            DispatchQueue.main.async { self.progress.done += 1 }
        }
        // 深いフォルダから、空のものだけ（rmdir は中身があれば消さない）
        for d in dirs.sorted(by: { $0.count > $1.count }) {
            var p = d
            while (p + "/").hasPrefix(r), p + "/" != r {
                let rest = (try? fm.contentsOfDirectory(atPath: p)) ?? ["?"]
                guard rest.allSatisfy({ $0 == ".DS_Store" }) else { break }
                for n in rest { unlink(p + "/" + n) }
                guard Self.erase(p, rmdir) == nil else { break }
                p = (p as NSString).deletingLastPathComponent
            }
        }
        return fails
    }

    /// 名前の形を変えながら消す。exFAT は「ガ」を 1 文字で記録していても、一覧では「カ＋゛」で返し、
    /// その名前のまま消そうとすると「見つからない」になる。戻り値は失敗の理由（消えたか、もう無ければ nil）
    private static func erase(_ path: String, _ call: (UnsafePointer<CChar>) -> Int32) -> String? {
        let dir = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        var why = ""
        for n in [name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping, name] {
            if call(dir + "/" + n) == 0 { return nil }
            if errno != ENOENT || why.isEmpty { why = reason() }
        }
        return FileManager.default.fileExists(atPath: path) ? why : nil
    }

    // MARK: 取り出す

    func eject() {
        guard !isBusy, let v = volume else { return }
        working = "取り出し中"
        progress = (0, 0)
        DispatchQueue.global().async {
            var err: String?
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: v.url) } catch { err = error.localizedDescription }
            DispatchQueue.main.async {
                self.working = nil
                self.result = err.map { "取り出せませんでした: \($0)" } ?? "「\(v.name)」を取り出しました。抜いて大丈夫です"
                self.ejected = err == nil
                self.refreshVolumes()
            }
        }
    }
}
