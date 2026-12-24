import SwiftUI
import AppKit

/// お気に入りチャンネルの登録と、新着の保存
struct FavoritesView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.folder) private var folderPath = Prefs.defaultFolder.path
    @State private var input = ""
    @State private var selection = Self.all
    @State private var removing: FavoriteChannel?

    /// 左の一覧の「すべての新着」（チャンネル ID と重ならない値）
    private static let all = ""

    private var favorites: FavoritesModel { model.favorites }
    /// 選んでいるチャンネル。nil なら「すべての新着」
    private var selected: FavoriteChannel? { favorites.channels.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 0) {
            addBar
            Divider()
            if favorites.channels.isEmpty && favorites.unregisteredFolders.isEmpty {
                empty
            } else {
                HSplitView {
                    channelList
                        .frame(minWidth: 190, idealWidth: 230, maxWidth: 340)
                    videoList
                        .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: 680, minHeight: 420)
        .onAppear { favorites.refreshFolders(root: model.folder) }
        .onChange(of: folderPath) { favorites.refreshFolders(root: model.folder) }
        .confirmationDialog("「\(removing?.name ?? "")」をお気に入りから外しますか？",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { c in
            Button("外す", role: .destructive) {
                if selection == c.id { selection = Self.all }
                favorites.remove(c.id)
            }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("保存した曲はそのまま残ります。")
        }
    }

    // MARK: 登録

    private var addBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("チャンネルの URL・@ハンドル、またはそのチャンネルの動画の URL", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(register)
                Button(action: register) { Label("登録", systemImage: "star") }
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || favorites.adding != nil || model.ytdlp == nil)
            }
            if let name = favorites.adding {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("\(name) を調べて登録しています…").font(.caption).foregroundStyle(.secondary)
                }
            } else if let e = favorites.addError {
                Text(e).font(.caption).foregroundStyle(.red).lineLimit(3)
            } else {
                Text("保存先に曲があるチャンネルは、保存済みの最新の曲より後に出た動画が「新着」になります。曲がなければ、登録したあとに出た動画が新着です。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    private func register() {
        model.addFavorite(input) { id in
            guard let id else { return }
            input = ""
            selection = id
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "star").font(.system(size: 44)).foregroundStyle(.tertiary)
            Text("よく聴くチャンネルを登録すると、新着だけをまとめて保存できます").foregroundStyle(.secondary)
            Text("検索結果や保存した曲の ☆ を押しても登録できます").font(.callout).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 左: チャンネル

    private var channelList: some View {
        List(selection: Binding(get: { selection }, set: { selection = $0 ?? Self.all })) {
            Label("すべての新着", systemImage: "sparkles")
                .badge(model.newVideos().count)
                .tag(Self.all)
            Section("お気に入り") {
                ForEach(favorites.channels) { c in
                    HStack(spacing: 4) {
                        Text(c.name).lineLimit(1)
                        if let e = favorites.errors[c.id] {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(e)
                        }
                    }
                    .badge(model.newVideos(in: c.id).count)
                    .tag(c.id)
                    .contextMenu {
                        Button("新着を確認") { model.checkFavorites(only: c.id) }
                            .disabled(favorites.isChecking)
                        Button("YouTube で開く") {
                            if let u = URL(string: c.url) { NSWorkspace.shared.open(u) }
                        }
                        Divider()
                        Button("お気に入りから外す…") { removing = c }
                    }
                }
            }
            if !favorites.unregisteredFolders.isEmpty {
                Section("保存先のチャンネル（未登録）") {
                    ForEach(favorites.unregisteredFolders, id: \.self) { name in
                        HStack {
                            Text(name).lineLimit(1)
                            Spacer()
                            Button { model.addFavorites(folders: [name]) } label: { Image(systemName: "star") }
                                .buttonStyle(.borderless)
                                .help("「\(name)」をお気に入りに登録")
                        }
                        .selectionDisabled()
                    }
                    Button("すべて登録") { model.addFavorites(folders: favorites.unregisteredFolders) }
                        .selectionDisabled()
                }
                .disabled(favorites.adding != nil || model.ytdlp == nil)
            }
        }
        .listStyle(.sidebar)
    }

    // MARK: 右: 動画

    @ViewBuilder private var videoList: some View {
        let rows = selected.map { c in c.latest.map { (channel: c, video: $0) } }
            ?? favorites.channels.flatMap { c in c.newVideos.map { (channel: c, video: $0) } }
        VStack(spacing: 0) {
            if let c = selected {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.name).font(.headline).lineLimit(1)
                        if let e = favorites.errors[c.id] {
                            Text("確認できませんでした: \(e)").font(.caption).foregroundStyle(.orange).lineLimit(2)
                        } else if let d = c.lastChecked {
                            Text("最後の確認: \(d.formatted(date: .numeric, time: .shortened))"
                                 + (c.folder.map { $0 == ChannelSorter.folderName(for: c.name) ? "" : "　（保存先のフォルダ: \($0)）" } ?? "")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("外す…") { removing = c }
                        .help("お気に入りから外す（保存した曲は残ります）")
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                Divider()
            }
            if rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle").font(.system(size: 36)).foregroundStyle(.tertiary)
                    Text(selected == nil ? "新着はありません" : "動画がありません").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(rows, id: \.video.id) { r in
                    ChannelVideoRow(channel: r.channel, video: r.video, showsChannel: selected == nil)
                }
                .listStyle(.inset)
            }
        }
    }

    // MARK: 足元

    private var footer: some View {
        let news = model.newVideos(in: selected?.id)
        return HStack(spacing: 10) {
            Button { model.checkFavorites() } label: { Label("新着を確認", systemImage: "arrow.clockwise") }
                .disabled(favorites.channels.isEmpty || favorites.isChecking || model.ytdlp == nil)
            if let name = favorites.checking {
                ProgressView().controlSize(.small)
                Text("\(name) を確認しています…").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if !news.isEmpty {
                Button("すべて見送る") { favorites.skip(news.map(\.video.id)) }
                    .help("保存しないで新着から外す")
            }
            Button {
                model.saveNew(in: selected?.id)
            } label: {
                Label(news.isEmpty ? "新着を保存" : "新着 \(news.count) 本を保存", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(news.isEmpty || !model.toolsReady)
            .help(selected == nil ? "すべてのチャンネルの新着だけを保存する" : "このチャンネルの新着だけを保存する")
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }
}

/// 動画 1 本の行
private struct ChannelVideoRow: View {
    @Environment(AppModel.self) private var model
    let channel: FavoriteChannel
    let video: ChannelVideo
    let showsChannel: Bool

    private var isNew: Bool { channel.pending.contains(video.id) }

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: video.thumbnailURL) { phase in
                if let img = phase.image {
                    img.resizable().aspectRatio(contentMode: .fill)
                } else {
                    Color(nsColor: .quaternaryLabelColor)
                }
            }
            .frame(width: 80, height: 45)
            .clipShape(RoundedRectangle(cornerRadius: 5))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if isNew {
                        Text("新着")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor, in: Capsule())
                    }
                    Text(video.title).font(.headline).lineLimit(1)
                }
                Text(showsChannel ? "\(channel.name) ・ \(video.detail)" : video.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            trailing
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button("YouTube で開く") {
                if let u = URL(string: video.url) { NSWorkspace.shared.open(u) }
            }
            if model.favorites.saved.contains(video.id) {
                Button("もう一度保存") { model.save(video, from: channel) }
            }
        }
    }

    @ViewBuilder private var trailing: some View {
        if let job = model.activeJob(for: video) {
            Text(job.statusText).font(.callout).foregroundStyle(.secondary)
        } else if model.favorites.saved.contains(video.id) {
            Label("保存済み", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
        } else if let reason = video.blockedReason {
            Text(reason).font(.callout).foregroundStyle(.secondary)
        } else {
            if isNew {
                Button("見送る") { model.favorites.skip([video.id]) }
                    .buttonStyle(.borderless)
                    .help("保存しないで新着から外す")
            }
            Button { model.save(video, from: channel) } label: { Label("保存", systemImage: "arrow.down.circle") }
                .disabled(!model.toolsReady)
        }
    }
}

/// 曲の行・検索結果の行に出す ☆（押すとそのチャンネルを登録する）
struct FavoriteStar: View {
    @Environment(AppModel.self) private var model
    let channelID: String

    var body: some View {
        let on = model.favorites.contains(channelID)
        Button {
            model.addFavorite(channelID)
        } label: {
            Image(systemName: on ? "star.fill" : "star")
                .foregroundStyle(on ? AnyShapeStyle(.yellow) : AnyShapeStyle(.secondary))
        }
        .disabled(on || model.favorites.adding != nil)
        .help(on ? "お気に入りに登録済みのチャンネル" : "このチャンネルをお気に入りに登録")
    }
}
