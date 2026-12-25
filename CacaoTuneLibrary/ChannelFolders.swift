import Foundation
import AVFoundation

/// 保存先の中のチャンネル名のフォルダを読む（お気に入りの登録に使う。ファイルは書き換えない）
enum ChannelFolders {
    private static let videoURLRegex = try! NSRegularExpression(pattern: #"(?:youtube\.com/watch\?v=|youtu\.be/)([A-Za-z0-9_-]{11})"#)

    private static func audioFiles(in dir: URL) -> [URL] { ChannelSorter.rootAudioFiles(in: dir) }

    /// 曲が入っているフォルダの名前（＝チャンネル名）
    static func names(in root: URL) -> [String] {
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false }
            .filter { $0.lastPathComponent != "その他" && !audioFiles(in: $0).isEmpty }   // 「その他」はチャンネル名が取れなかった曲の置き場
            .map { $0.lastPathComponent.precomposedStringWithCanonicalMapping }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// フォルダの中の曲の動画 ID。ファイル名の末尾の [動画ID]、無ければ曲に埋め込んだ URL（コメント）から
    static func videoIDs(in dir: URL) async -> [String] {
        var ids: [String] = []
        for f in audioFiles(in: dir) {
            let suffix = RenameItem.splitID(f.deletingPathExtension().lastPathComponent).1
            if !suffix.isEmpty {
                ids.append(suffix.trimmingCharacters(in: CharacterSet(charactersIn: " []")))
            } else if let id = await embeddedID(of: f) {
                ids.append(id)
            }
        }
        return ids
    }

    private static func embeddedID(of file: URL) async -> String? {
        guard let meta = try? await AVURLAsset(url: file).load(.metadata) else { return nil }
        for item in meta {
            // 説明文にはほかの動画の URL も書かれているので、値の全体が URL のものだけを見る
            guard let s = try? await item.load(.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  s.hasPrefix("http"), !s.contains(where: \.isWhitespace),
                  let m = videoURLRegex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let r = Range(m.range(at: 1), in: s) else { continue }
            return String(s[r])
        }
        return nil
    }
}
