import SwiftUI
import AppKit

enum AppInfo {
    static let name = "CacaoTuneLibrary"
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }
}

/// ウインドウを閉じたらアプリも終了する。ダウンロード中なら確認してから。
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var model: AppModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model, model.isBusy || model.isUsbWorking else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = model.isUsbWorking ? "USB メモリの作業の途中です" : "ダウンロードの途中です"
        alert.informativeText = model.isUsbWorking ? "中止して終了しますか？（まだコピーしていない曲は USB に入りません）" : "中止して終了しますか？（途中のファイルは残りません）"
        alert.addButton(withTitle: "中止して終了")
        alert.addButton(withTitle: "キャンセル")
        if alert.runModal() == .alertFirstButtonReturn {
            model.cancelAll()
            return .terminateNow
        }
        return .terminateCancel
    }
}

@main
struct CacaoTuneLibraryApp: App {
    @State private var model = AppModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window(AppInfo.name, id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 620, minHeight: 440)
                .onAppear { AppDelegate.model = model }
        }
        .defaultSize(width: 720, height: 520)
        Window("お気に入りチャンネル", id: "favorites") {
            FavoritesView()
                .environment(model)
        }
        .defaultSize(width: 860, height: 600)
        Window("ファイル名を整える", id: "rename") {
            RenameView()
                .environment(model)
        }
        .defaultSize(width: 820, height: 600)
        Window("曲の情報を整える", id: "tags") {
            TagView()
                .environment(model)
        }
        .defaultSize(width: 980, height: 680)
        Window("USB にコピー", id: "usb") {
            UsbView()
                .environment(model)
        }
        .defaultSize(width: 940, height: 680)
        Settings {
            SettingsView()
                .environment(model)
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("\(AppInfo.name) について") {
                    NSApp.orderFrontStandardAboutPanel(options: [
                        .applicationVersion: AppInfo.version,
                        .version: "",
                        .credits: NSAttributedString(string: "YouTube の URL から音声だけを m4a / mp3 にして、チャンネルごとの棚に並べる。\n実作業は yt-dlp と ffmpeg（Homebrew）。\n個人で聴く範囲でお使いください。"),
                    ])
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("クリップボードの URL を追加") { model.addFromClipboard() }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                Button("保存先を Finder で開く") { model.revealFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Divider()
                FavoritesMenuButtons(model: model)
                Divider()
                RenameMenuButton()
                Button("直下の曲をチャンネルのフォルダに振り分ける") { model.sortIntoChannelFolders() }
                Button("保存先に残ったカバー画像（jpg）を片づける") { model.tidyFolder() }
            }
        }
    }
}

/// お気に入りチャンネルの窓を開く・新着を確認する
private struct FavoritesMenuButtons: View {
    @Environment(\.openWindow) private var openWindow
    let model: AppModel
    var body: some View {
        Button("お気に入りチャンネル…") { openWindow(id: "favorites") }
            .keyboardShortcut("f", modifiers: [.command, .shift])
        Button("お気に入りの新着を確認") { openWindow(id: "favorites"); model.checkFavorites() }
            .disabled(model.favorites.channels.isEmpty || model.favorites.isChecking || model.ytdlp == nil)
    }
}

/// メニューから「ファイル名を整える」の窓を開く（openWindow は View の中でしか取れない）
private struct RenameMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("保存した曲のファイル名を整える…") { openWindow(id: "rename") }
            .keyboardShortcut("r", modifiers: [.command])
        Button("保存した曲の情報（タイトル・アーティストなど）を整える…") { openWindow(id: "tags") }
            .keyboardShortcut("i", modifiers: [.command, .shift])
        Button("車で聴く曲を USB にコピー…") { openWindow(id: "usb") }
            .keyboardShortcut("u", modifiers: [.command, .shift])
    }
}
