import Foundation

/// ファイル名を書き換えた記録。アプリを閉じたあとでも、新しい回から順に元の名前へ戻せる
enum RenameHistory {
    struct Pair: Codable {
        var channel: String            // チャンネル名のフォルダ（直下なら空）
        var from: String               // 元のファイル名（拡張子つき）
        var to: String                 // 新しいファイル名
    }
    struct Batch: Codable, Identifiable {
        var id = UUID()
        var date = Date()
        var folder: String             // 保存先
        var pairs: [Pair]
    }

    private static let keep = 30
    private static var file: URL { AppSupport.dir.appendingPathComponent("rename-history.json") }

    static func all() -> [Batch] {
        guard let d = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([Batch].self, from: d)) ?? []
    }

    static func last(in folder: URL) -> Batch? { all().last { $0.folder == folder.path } }

    /// 足す・差し替える（曲が 1 つも無ければ記録ごと消す）
    static func put(_ batch: Batch) throws {
        var list = all()
        if let i = list.firstIndex(where: { $0.id == batch.id }) {
            if batch.pairs.isEmpty { list.remove(at: i) } else { list[i] = batch }
        } else if !batch.pairs.isEmpty {
            list.append(batch)
        }
        try write(list)
    }

    static func remove(_ id: UUID) throws { try write(all().filter { $0.id != id }) }

    private static func write(_ list: [Batch]) throws {
        try FileManager.default.createDirectory(at: AppSupport.dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(Array(list.suffix(keep))).write(to: file, options: .atomic)
    }

    /// 1 曲の名前を変える（同じ名前の jpg / png があれば一緒に）
    static func move(in dir: URL, from: String, to: String) throws {
        let fm = FileManager.default
        let src = dir.appendingPathComponent(from), dst = dir.appendingPathComponent(to)
        try fm.moveItem(at: src, to: dst)
        for ext in ["jpg", "jpeg", "png"] {
            let side = src.deletingPathExtension().appendingPathExtension(ext)
            if fm.fileExists(atPath: side.path) {
                try? fm.moveItem(at: side, to: dst.deletingPathExtension().appendingPathExtension(ext))
            }
        }
    }
}
