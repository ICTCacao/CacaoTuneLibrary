import Foundation

/// yt-dlp / ffmpeg の場所を探す。Homebrew（Apple Silicon / Intel）と ~/.local/bin を見る。
enum Tools {
    /// アプリが自分で取ってきた道具の置き場（Homebrew なしで使えるようにするため）
    static let appToolsDir = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CacaoTuneLibrary/tools", isDirectory: true)

    /// Homebrew を先に見る（すでに入れている人はそれを使う）。なければアプリが用意したもの
    static let searchDirs: [String] = [
        "/opt/homebrew/bin", "/usr/local/bin",
        appToolsDir.path,
        NSHomeDirectory() + "/.local/bin", "/usr/bin",
    ]

    /// その道具が、アプリが用意したもの（= アプリ自身で更新できるもの）か
    static func isAppManaged(_ url: URL?) -> Bool {
        url?.deletingLastPathComponent().path == appToolsDir.path
    }

    /// 設定で指定があればそれを、なければ探して返す
    static func locate(_ name: String, override: String) -> URL? {
        let o = override.trimmingCharacters(in: .whitespaces)
        if !o.isEmpty {
            let p = (o as NSString).expandingTildeInPath
            return FileManager.default.isExecutableFile(atPath: p) ? URL(fileURLWithPath: p) : nil
        }
        for dir in searchDirs {
            let p = dir + "/" + name
            if FileManager.default.isExecutableFile(atPath: p) { return URL(fileURLWithPath: p) }
        }
        return nil
    }

    static var brew: URL? { locate("brew", override: "") }

    /// 外部プロセスに渡す PATH。アプリから起動すると PATH がほぼ空なので、Homebrew の場所を足す
    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = searchDirs.joined(separator: ":")
        env["PATH"] = extra + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["LANG"] = "ja_JP.UTF-8"
        return env
    }

    /// `tool --version` などを同期で実行して出力を返す（短時間で終わるものだけに使う）
    static func run(_ exe: URL, _ args: [String], timeout: TimeInterval = 20) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        p.environment = environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error.localizedDescription)") }
        // 出力が多い（64KB を超える）と、読まずに待つだけでは相手が書けずに止まるので、読みながら待つ
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        // 行頭のタブは意味を持つ（--print の空の項目）ので、改行だけ落とす
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
    }
}
