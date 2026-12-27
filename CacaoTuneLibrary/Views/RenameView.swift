import SwiftUI
import AppKit

/// 保存した曲をチャンネルごとに並べ、検索・置換や整理の決まりで名前を作って、最後にまとめて書き換える
struct RenameView: View {
    @Environment(AppModel.self) private var appModel
    @AppStorage(Prefs.folder) private var folderPath = Prefs.defaultFolder.path
    @State private var model: RenameModel?

    var body: some View {
        Group {
            if let model {
                RenameBody(model: model, store: model.store)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { load() }
        .onChange(of: folderPath) { load() }
    }

    private func load() {
        let m = appModel.renameModel
        m.open()
        model = m
    }
}

private struct RenameBody: View {
    @Environment(AppModel.self) private var appModel
    @Bindable var model: RenameModel
    @Bindable var store: RuleStore
    @AppStorage("showRenameRules") private var showRules = true
    @State private var confirmCommit = false
    @State private var confirmUndo = false
    @State private var showFailures = false
    @State private var editing: CleanRule?
    @State private var phrases: PhraseList?
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchBar.padding()
            Divider()
            HStack(spacing: 0) {
                list.frame(maxWidth: .infinity, maxHeight: .infinity)
                if showRules {
                    Divider()
                    RulePanel(model: model, store: store, editing: $editing) {
                        phrases = PhraseList(items: model.findPhrases())
                    }
                    .frame(width: 290)
                }
            }
            Divider()
            footer.padding(.horizontal).padding(.vertical, 8)
        }
        .disabled(model.busy != nil)
        .overlay {
            if let b = model.busy {
                ProgressView(b).padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .frame(minWidth: 860, minHeight: 520)
        .onAppear {
            searchFocused = true
            // 動作確認用: 起動と同時に決まりをかける / 語を探す
            let env = ProcessInfo.processInfo.environment["CACAOTUNELIBRARY_RENAME"]
            if env == "rules" || env == "phrases" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    if env == "rules" { model.runEnabledRules() } else { phrases = PhraseList(items: model.findPhrases()) }
                }
            }
        }
        .onChange(of: model.scope) { model.countRepairs() }
        .onChange(of: model.failures) { showFailures = !model.failures.isEmpty }
        .sheet(item: $editing) { r in RuleEditor(rule: r, model: model, store: store) }
        .sheet(item: $phrases) { p in PhraseSheet(phrases: p.items, model: model, store: store) }
        .alert("\(model.changedCount) 件のファイル名を書き換えます", isPresented: $confirmCommit) {
            Button("更新") { model.commit() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("曲の中のタイトル（タグ）はそのままです。書き換えたあとでも「前回の更新を元に戻す」で戻せます。")
        }
        .alert("前回の更新を元に戻します", isPresented: $confirmUndo) {
            Button("元に戻す") { model.undoLastCommit() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            if let b = model.lastBatch {
                Text("\(b.date.formatted(date: .numeric, time: .shortened)) に書き換えた \(b.pairs.count) 件を、元のファイル名に戻します。")
            }
        }
        .alert("\(model.failures.count) 件は名前を変えられませんでした", isPresented: $showFailures) {
            Button("OK") {}
        } message: {
            Text(model.failures.prefix(8).joined(separator: "\n") + (model.failures.count > 8 ? "\nほか \(model.failures.count - 8) 件" : ""))
        }
    }

    // MARK: 上: 検索・置換

    private var searchBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("検索", text: $model.search)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .onSubmit { model.applyReplace() }
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                TextField("置換（空なら削除）", text: $model.replacement)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.applyReplace() }
                Button("置換") { model.applyReplace() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.search.isEmpty)
                Button("決まりに登録…") { editing = model.ruleFromSearch() }
                    .disabled(model.search.isEmpty)
                    .help("この検索・置換を「整理の決まり」に入れて、次からも使えるようにする")
            }
            HStack(spacing: 14) {
                Toggle("正規表現", isOn: $model.useRegex)
                Toggle("大文字小文字を区別しない", isOn: $model.ignoreCase)
                Picker("対象", selection: $model.scope) {
                    Text("すべてのチャンネル").tag("")
                    ForEach(model.channels.filter { !$0.isEmpty }, id: \.self) { ch in
                        Text(ch).tag(ch)
                    }
                }
                .frame(maxWidth: 300)
                Spacer()
                if model.repairCount > 0 {
                    Button("化けそうな文字を直す（\(model.repairCount) 曲）") { model.repairNames() }
                        .help("車のナビなどで化けそうな文字を直します。⧸ は ／ に、飾り文字は普通の英字に。絵文字は消します")
                }
                Toggle("変更だけ表示", isOn: $model.showChangedOnly)
                Button { withAnimation { showRules.toggle() } } label: { Image(systemName: "sidebar.right") }
                    .help("整理の決まりを出す・隠す")
            }
            if let e = model.regexError {
                Text(e).font(.caption).foregroundStyle(.red)
            } else {
                Text("置換も決まりも「新しい名前」に対してかかるので、何度でも重ねられます。「更新」を押すまでファイルは変わりません。末尾の動画 ID「 [xxxxxxxxxxx]」は隠してあり、更新のとき自動で付け直します。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 中: チャンネルごとの一覧

    private var shownGroups: [RenameModel.Group] {
        let g = model.scope.isEmpty ? model.groups : model.groups.filter { $0.channel == model.scope }
        guard model.showChangedOnly else { return g }
        return g.map { .init(channel: $0.channel, items: $0.items.filter(\.isChanged)) }.filter { !$0.items.isEmpty }
    }

    @ViewBuilder private var list: some View {
        if model.items.isEmpty {
            VStack(spacing: 8) {
                if !model.ready {
                    ProgressView("曲を調べています…")
                } else {
                    Image(systemName: "folder").font(.system(size: 40)).foregroundStyle(.tertiary)
                    Text(model.folderMissing ? "保存先が見つかりません（ディスクはつながっていますか）" : "保存先に m4a / mp3 がありません").foregroundStyle(.secondary)
                    Text((model.folder.path as NSString).abbreviatingWithTildeInPath).font(.caption).foregroundStyle(.tertiary)
                }
            }
        } else {
            List {
                ForEach(shownGroups) { g in
                    Section {
                        ForEach(g.items) { item in
                            RenameRow(item: item, model: model)
                        }
                    } header: {
                        HStack {
                            Image(systemName: g.channel.isEmpty ? "folder" : "person.crop.rectangle")
                            Text(RenameModel.label(for: g.channel))
                            Text("\(g.items.count) 曲").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    // MARK: 下: 状態と更新

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text((model.folder.path as NSString).abbreviatingWithTildeInPath)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if model.refreshing { ProgressView().controlSize(.mini) }
                if model.folderMissing, !model.items.isEmpty {
                    Label("保存先が見つかりません。前に読んだ一覧です", systemImage: "externaldrive.badge.exclamationmark").foregroundStyle(.orange)
                }
                Spacer()
                if let r = model.lastResult { Text(r).foregroundStyle(.secondary).lineLimit(1) }
                if model.errorCount > 0 {
                    Label("\(model.errorCount) 件に問題", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Button("問題のある行を戻す") { model.resetErrors() }.controlSize(.small)
                }
            }
            .font(.caption)
            HStack {
                Button {
                    model.refresh(reloadImages: true)
                } label: { Label("読み直す", systemImage: "arrow.clockwise") }
                    .help("フォルダの中身とカバー画像を読み直す。書きかけの名前は残ります")
                if model.groups.contains(where: { $0.channel.isEmpty }) {
                    Button {
                        appModel.sortIntoChannelFolders { model.refresh() }
                    } label: { Label("直下の曲を振り分ける", systemImage: "folder.badge.gearshape") }
                        .help("直下にある曲を、埋め込んだチャンネル名のフォルダへ移します")
                }
                Button { confirmUndo = true } label: { Label("前回の更新を元に戻す…", systemImage: "clock.arrow.circlepath") }
                    .disabled(model.lastBatch == nil)
                    .help(model.lastBatch.map { "\($0.date.formatted(date: .numeric, time: .shortened)) に書き換えた \($0.pairs.count) 件のファイル名を元に戻す" } ?? "書き換えの記録はありません")
                Spacer()
                Button { model.undoEdit() } label: { Label("1 つ戻す", systemImage: "arrow.uturn.backward") }
                    .disabled(model.undoLabels.isEmpty)
                    .keyboardShortcut("z", modifiers: [.command, .option])
                    .help(model.undoLabels.last.map { "「\($0)」の前に戻す（⌥⌘Z）" } ?? "置換や決まりをかける前に戻す（⌥⌘Z）")
                Button("すべて元に戻す") { model.resetAll() }
                    .disabled(model.changedCount == 0)
                Text(model.changedCount == 0 ? "変更なし" : "\(model.changedCount) 件を変更").foregroundStyle(.secondary)
                Button("更新") { confirmCommit = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.changedCount == 0 || model.errorCount > 0)
            }
        }
    }
}

private struct RenameRow: View {
    @Bindable var item: RenameItem
    let model: RenameModel

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Group {
                if let img = item.icon {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else {
                    Image(systemName: "music.note").foregroundStyle(.secondary)
                }
            }
            .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    TextField("新しい名前", text: $item.newBase)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .onChange(of: item.newBase) { model.validateSoon() }
                    if !item.idSuffix.isEmpty {
                        Text("[ID]").font(.caption).foregroundStyle(.tertiary).help("動画 ID\(item.idSuffix) は隠してあります。更新のとき自動で付きます")
                    }
                    Text(".\(item.ext)").foregroundStyle(.secondary)
                }
                if item.isChanged {
                    Text("元: \(item.originalBase)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let e = item.error {
                    Text(e).font(.caption).foregroundStyle(.red)
                }
            }
            Spacer()
            if item.isChanged {
                Button {
                    model.reset(item)
                } label: { Image(systemName: "arrow.uturn.backward") }
                    .buttonStyle(.borderless)
                    .help("この行を元に戻す")
            }
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless)
                .help("Finder で表示")
        }
        .padding(.vertical, 2)
        .background(item.isChanged ? Color.accentColor.opacity(0.08) : Color.clear)
    }
}
