import Foundation
import AppKit
import AVFoundation
import ImageIO

/// 保存先の曲の索引（ファイル名・更新日時・小さなカバー画像・タグ）。
/// 外付けディスクの 1,000 曲を超える棚は、アイコンやタグを 1 曲ずつ読むと遅いので、一度読んだものをここに置いておく。
/// 置き場所は曲のフォルダではなく Mac 本体（Application Support）。ディスクが眠っていてもすぐ一覧を出せる
final class LibraryIndex: @unchecked Sendable {
    struct Entry: Codable {
        var channel: String            // チャンネル名のフォルダ（直下なら空）
        var name: String               // ファイル名（拡張子つき）
        var mtime: Double              // 更新日時。変わっていたら画像とタグを読み直す
        var thumb: Data?               // 小さな正方形のカバー画像（JPEG）
        var thumbDone = false          // 画像を探し終えたか（無かった曲を何度も探さない）
        var tags: [String: String]?    // 曲の中の情報（TagField.rawValue → 値）
    }
    /// フォルダを読んで見つけた 1 曲
    struct Found {
        let url: URL
        let channel: String
        let mtime: Double
        var key: String { LibraryIndex.key(channel, url.lastPathComponent) }
    }
    private struct Stored: Codable { var folder: String; var entries: [Entry] }

    let folder: URL
    private let file: URL
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var loaded = false
    private var dirty = false
    private let saveLock = NSLock()

    private static var cache: [String: LibraryIndex] = [:]
    private static let cacheLock = NSLock()

    /// 同じ保存先なら同じ索引を使う（ファイル名の窓と、曲の情報の窓で共有する）
    static func shared(for folder: URL) -> LibraryIndex {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let i = cache[folder.path] { return i }
        let i = LibraryIndex(folder: folder)
        cache[folder.path] = i
        return i
    }

    private init(folder: URL) {
        self.folder = folder
        // 保存先ごとに 1 ファイル。名前はパスから作る（FNV-1a）
        var h: UInt64 = 0xcbf29ce484222325
        for b in folder.path.precomposedStringWithCanonicalMapping.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        file = AppSupport.dir.appendingPathComponent("index", isDirectory: true).appendingPathComponent(String(h, radix: 16) + ".plist")
    }

    static func key(_ channel: String, _ name: String) -> String {
        (channel + "/" + name).precomposedStringWithCanonicalMapping
    }

    // MARK: 索引の読み書き

    /// 前に作った索引を読む（1 回だけ）。中身を返す
    func load() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        if !loaded {
            loaded = true
            if let d = try? Data(contentsOf: file), let s = try? PropertyListDecoder().decode(Stored.self, from: d) {
                for e in s.entries { entries[Self.key(e.channel, e.name)] = e }
            }
        }
        return Array(entries.values)
    }

    func entry(_ key: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]
    }

    /// 変わっていれば書き出す
    func save() {
        saveLock.lock(); defer { saveLock.unlock() }
        lock.lock()
        guard dirty else { lock.unlock(); return }
        dirty = false
        let snapshot = Stored(folder: folder.path, entries: Array(entries.values))
        lock.unlock()
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try enc.encode(snapshot).write(to: file, options: .atomic)
        } catch {
            lock.lock(); dirty = true; lock.unlock()
        }
    }

    // MARK: フォルダとの突き合わせ

    /// 保存先の m4a / mp3 を集めて、索引をいまの中身に合わせる。保存先が見つからない（ディスクが外れている）なら nil で、索引は残す
    func sync() -> [Found]? {
        _ = load()
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]
        guard let top = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return nil }
        var found: [Found] = []
        func add(_ u: URL, _ channel: String) {
            guard ["m4a", "mp3"].contains(u.pathExtension.lowercased()) else { return }
            let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
            found.append(Found(url: u, channel: channel, mtime: m))
        }
        for e in top {
            if (try? e.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false {
                guard let files = try? fm.contentsOfDirectory(at: e, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
                    if fm.fileExists(atPath: folder.path) { continue }   // 読めないフォルダだけ飛ばす
                    return nil                                          // 途中でディスクが外れた
                }
                for f in files { add(f, e.lastPathComponent) }
            } else {
                add(e, "")
            }
        }
        lock.lock(); defer { lock.unlock() }
        var next: [String: Entry] = [:]
        for f in found {
            let k = f.key
            if let old = entries[k], abs(old.mtime - f.mtime) < 0.001 { next[k] = old } else {
                next[k] = Entry(channel: f.channel, name: f.url.lastPathComponent, mtime: f.mtime)
                dirty = true
            }
        }
        if next.count != entries.count { dirty = true }
        entries = next
        return found
    }

    /// 画像を読み直すために、覚えている画像を忘れる
    func forgetThumbs() {
        lock.lock(); defer { lock.unlock() }
        for k in entries.keys { entries[k]?.thumb = nil; entries[k]?.thumbDone = false }
        dirty = true
    }

    func setThumb(_ data: Data?, for key: String) {
        lock.lock(); defer { lock.unlock() }
        guard entries[key] != nil else { return }
        entries[key]?.thumb = data
        entries[key]?.thumbDone = true
        dirty = true
    }

    func setTags(_ tags: [String: String], for key: String) {
        lock.lock(); defer { lock.unlock() }
        guard entries[key] != nil else { return }
        entries[key]?.tags = tags
        dirty = true
    }

    /// 自分でタグを書き換えたあと。画像は変わっていないので、更新日時だけ合わせて残す
    func tagsWritten(_ tags: [String: String], url: URL, key: String) {
        var u = url
        u.removeAllCachedResourceValues()
        let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        lock.lock(); defer { lock.unlock() }
        guard entries[key] != nil else { return }
        entries[key]?.tags = tags
        entries[key]?.mtime = m
        dirty = true
    }

    /// 名前を変えた曲。画像・タグは引き継ぐ
    func renamed(channel: String, from: String, to: String) {
        lock.lock(); defer { lock.unlock() }
        guard var e = entries.removeValue(forKey: Self.key(channel, from)) else { return }
        e.name = to
        entries[Self.key(channel, to)] = e
        dirty = true
    }

    // MARK: カバー画像

    private static let thumbSize = 128

    /// 一覧に出す小さな画像。Finder のアイコン（カバー画像）があればそれ、無ければ曲に埋め込んだカバー画像
    static func makeThumb(for url: URL) async -> Data? {
        if hasCustomIcon(url) {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            var r = NSRect(x: 0, y: 0, width: thumbSize, height: thumbSize)
            if let cg = icon.cgImage(forProposedRect: &r, context: nil, hints: nil), let d = jpeg(cg) { return d }
        }
        guard let meta = try? await AVURLAsset(url: url).load(.commonMetadata) else { return nil }
        for item in meta where item.commonKey == .commonKeyArtwork {
            guard let data = try? await item.load(.dataValue),
                  let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: thumbSize * 2,
                  ] as CFDictionary) else { continue }
            return jpeg(cg)
        }
        return nil
    }

    /// Finder の情報に「カスタムアイコンあり」の印（kHasCustomIcon）が立っているか
    private static func hasCustomIcon(_ url: URL) -> Bool {
        var info = [UInt8](repeating: 0, count: 32)
        let n = url.withUnsafeFileSystemRepresentation { p in p.map { getxattr($0, "com.apple.FinderInfo", &info, 32, 0, 0) } ?? -1 }
        return n >= 10 && info[8] & 0x04 != 0
    }

    /// 中央を正方形に切り抜いて JPEG にする
    private static func jpeg(_ cg: CGImage) -> Data? {
        let n = thumbSize
        guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        let w = CGFloat(cg.width), h = CGFloat(cg.height), s = CGFloat(n) / min(w, h)
        ctx.draw(cg, in: CGRect(x: (CGFloat(n) - w * s) / 2, y: (CGFloat(n) - h * s) / 2, width: w * s, height: h * s))
        guard let out = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: out).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    /// まだ画像のない曲を、2 本ずつ並べて読む（回転するディスクでは増やしても速くならない）
    func fillThumbs(_ list: [Found], onThumb: @escaping @Sendable (String, Data?) -> Void) async {
        let todo = list.filter { f in entry(f.key).map { !$0.thumbDone } ?? false }
        guard !todo.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            var it = todo.makeIterator()
            func next() -> Bool {
                guard !Task.isCancelled, let f = it.next() else { return false }
                group.addTask(priority: .utility) {
                    let d = await Self.makeThumb(for: f.url)
                    // 途中で止めた・ディスクが外れたときは「画像なし」と覚えない
                    if d == nil, Task.isCancelled || !FileManager.default.fileExists(atPath: f.url.path) { return }
                    self.setThumb(d, for: f.key)
                    onThumb(f.key, d)
                }
                return true
            }
            for _ in 0..<2 { _ = next() }
            var n = 0
            while await group.next() != nil {
                n += 1
                if n % 300 == 0 { save() }   // 途中でアプリを閉じても、読んだぶんは残す
                _ = next()
            }
        }
        save()
    }
}
