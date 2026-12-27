import SwiftUI
import AppKit

/// 選んだ曲を、車のナビで化けない名前とタグにして USB メモリにコピーする窓。USB の掃除もここで
struct UsbView: View {
    @Environment(AppModel.self) private var appModel
    @State private var model: UsbModel?

    var body: some View {
        Group {
            if let model { UsbBody(model: model) } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(minWidth: 820, minHeight: 520)
        .onAppear {
            let m = appModel.usbModel
            model = m
            m.refreshVolumes()
            m.scan()
        }
    }
}

private struct UsbBody: View {
    enum Tab: Hashable { case copy, clean }
    enum Show: String, CaseIterable, Identifiable {
        case all = "すべての曲", picked = "選んだ曲", unpicked = "外した曲", missing = "USB にない・古い曲", fixes = "文字を直す曲", remaining = "化けるかもしれない曲"
        var id: String { rawValue }
    }
    enum Ask: Identifiable {
        case replace, deleteChecked, deleteAll
        var id: Self { self }
    }

    @Bindable var model: UsbModel
    @AppStorage(Prefs.usbTitleFromName) private var titleFromName = true
    @AppStorage(Prefs.usbMode) private var modeRaw = UsbModel.Mode.replaceAll.rawValue
    @State private var tab = ProcessInfo.processInfo.environment["CACAOTUNELIBRARY_USB"] == "clean" ? Tab.clean : Tab.copy
    @State private var show = Show.all
    @State private var search = ""
    @State private var onlyExtra = false
    @State private var ask: Ask?
    @State private var showFailures = false

    private var mode: UsbModel.Mode { UsbModel.Mode(rawValue: modeRaw) ?? .replaceAll }

    var body: some View {
        VStack(spacing: 0) {
            header.padding()
            Divider()
            Group {
                if tab == .copy { copyList } else { cleanList }
            }
            .disabled(model.working != nil)
            Divider()
            footer.padding(.horizontal).padding(.vertical, 8)
        }
        .onChange(of: titleFromName) { model.scan() }
        .alert(askTitle, isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), presenting: ask) { a in
            switch a {
            case .replace: Button("消して入れ直す", role: .destructive) { model.start(.replaceAll) }
            case .deleteChecked: Button("削除", role: .destructive) { model.delete(model.files.filter(\.checked)) }
            case .deleteAll: Button("全部削除", role: .destructive) { model.delete(model.files) }
            }
            Button("キャンセル", role: .cancel) {}
        } message: { a in Text(askMessage(a)) }
        .alert("\(model.failures.count) 件の失敗", isPresented: $showFailures) {
            Button("OK") {}
        } message: {
            Text(model.failures.prefix(8).joined(separator: "\n") + (model.failures.count > 8 ? "\nほか \(model.failures.count - 8) 件" : ""))
        }
    }

    // MARK: 確認

    private var volumeName: String { model.volume?.name ?? "USB" }
    private var askTitle: String {
        switch ask {
        case .replace: "「\(volumeName)」の \(model.files.count) 曲を消して、\(model.jobs(.replaceAll).count) 曲を入れ直します"
        case .deleteChecked: "「\(volumeName)」から \(model.files.filter(\.checked).count) 曲を削除します"
        case .deleteAll: "「\(volumeName)」の \(model.files.count) 曲を全部削除します"
        case nil: ""
        }
    }
    private func askMessage(_ a: Ask) -> String {
        let extra = (a == .deleteChecked ? model.files.filter(\.checked) : model.files).filter { !$0.inLibrary }.count
        return "ゴミ箱には入らず、すぐに消えます。Mac の保存先の曲はそのままです。"
            + (extra > 0 ? "\n\nこのうち \(extra) 曲は USB にだけあり、保存先に同じ名前の曲がありません。" : "")
            + (model.otherFiles > 0 ? "\n\n曲（m4a / mp3）ではない \(model.otherFiles) 個のファイルは残します。" : "")
    }

    // MARK: 上

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Picker("USB メモリ", selection: $model.volumeID) {
                    if model.volume == nil { Text(model.volumes.isEmpty ? "見つかりません" : "選んでください").tag(model.volumeID) }
                    ForEach(model.volumes) { v in Text("\(v.name)（\(v.format)）").tag(v.id) }
                }
                .frame(maxWidth: 380)
                .disabled(model.isBusy)
                if let v = model.volume {
                    Text("\(model.files.count) 曲・空き \(UsbModel.bytes(v.free))").foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.eject() } label: { Label("取り出す", systemImage: "eject") }
                    .disabled(model.volume == nil || model.isBusy)
                Picker("", selection: $tab) {
                    Text("コピーする").tag(Tab.copy)
                    Text("USB を掃除").tag(Tab.clean)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 200)
                .disabled(model.working != nil)
            }
            HStack(spacing: 10) {
                TextField("曲名・チャンネル名で絞り込み", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                if tab == .copy {
                    Picker("表示", selection: $show) { ForEach(Show.allCases) { Text($0.rawValue).tag($0) } }
                        .fixedSize()
                    Button("表示中を全部選ぶ") { model.pick(shownSongs, true) }
                    Button("表示中を全部外す") { model.pick(shownSongs, false) }
                    Spacer()
                } else {
                    Toggle("USB にだけある曲（\(model.onlyOnUsb)）", isOn: $onlyExtra)
                    Button("表示中を全部選ぶ") { for f in shownFiles { f.checked = true } }
                    Button("選択を解除") { for f in model.files { f.checked = false } }
                    Spacer()
                }
            }
            .disabled(model.working != nil)
            if tab == .copy {
                HStack(spacing: 14) {
                    Picker("方法", selection: $modeRaw) { ForEach(UsbModel.Mode.allCases) { Text($0.label).tag($0.rawValue) } }
                        .pickerStyle(.radioGroup).horizontalRadioGroupLayout()
                    Toggle("タイトルをファイル名にそろえる", isOn: $titleFromName)
                        .help("USB に入れる曲だけ、タイトル（タグ）をファイル名（動画 ID なし）にします")
                    Spacer()
                }
                .disabled(model.isBusy)
            }
            Text(tab == .copy
                 ? "化けそうな文字（分かれた濁点・⧸・絵文字・飾り文字）は、USB に入れる曲のファイル名とタグで直します。Mac の保存先の曲は変わりません。外した曲は次も外れたままです。"
                 : "消すのは USB の曲（m4a / mp3）と、空になったフォルダだけです。Mac の保存先の曲は消えません。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: コピーする曲

    private var shownSongs: [UsbSong] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return model.songs.filter { s in
            let ok = switch show {
            case .all: true
            case .picked: s.picked
            case .unpicked: !s.picked
            case .missing: s.state != .same && s.state != .done
            case .fixes: !s.fixes.isEmpty
            case .remaining: !s.remaining.isEmpty
            }
            return ok && (q.isEmpty || s.fileBase.localizedStandardContains(q) || s.channel.localizedStandardContains(q))
        }
    }

    @ViewBuilder private var copyList: some View {
        let shown = Dictionary(grouping: shownSongs, by: \.channel)
        if model.scanning, model.songs.isEmpty {
            waiting
        } else if model.folderMissing {
            message("保存先が見つかりません", model.folder.path)
        } else if shown.isEmpty {
            message("当てはまる曲がありません", nil)
        } else {
            List {
                ForEach(model.channels.filter { shown[$0] != nil }, id: \.self) { ch in
                    let list = shown[ch] ?? []
                    Section {
                        ForEach(list) { s in SongRow(song: s, model: model) }
                    } header: {
                        let n = list.filter(\.picked).count
                        HStack {
                            CheckMark(on: n == list.count, mixed: n > 0 && n < list.count) { model.pick(list, n < list.count) }
                                .help("このチャンネルの、表示中の曲をまとめて選ぶ・外す")
                            Text(RenameModel.label(for: ch))
                            Text("\(n) / \(list.count) 曲").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    // MARK: USB の中の曲

    private var shownFiles: [UsbFile] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return model.files.filter { f in (!onlyExtra || !f.inLibrary) && (q.isEmpty || f.id.localizedStandardContains(q)) }
    }

    @ViewBuilder private var cleanList: some View {
        let shown = Dictionary(grouping: shownFiles, by: \.dir)
        if model.volume == nil {
            message("USB メモリをつないでください", nil)
        } else if model.scanning, model.files.isEmpty {
            waiting
        } else if shown.isEmpty {
            message(model.files.isEmpty ? "USB に曲はありません" : "当てはまる曲がありません", nil)
        } else {
            List {
                ForEach(shown.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { d in
                    let list = shown[d] ?? []
                    Section {
                        ForEach(list) { f in FileRow(file: f) }
                    } header: {
                        let n = list.filter(\.checked).count
                        HStack {
                            CheckMark(on: n == list.count, mixed: n > 0 && n < list.count) { for f in list { f.checked = n < list.count } }
                            Text(d.isEmpty ? "（USB の直下）" : d)
                            Text("\(list.count) 曲").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    // MARK: 下

    private var footer: some View {
        HStack(spacing: 10) {
            Button { model.refreshVolumes(); model.scan() } label: { Label("調べ直す", systemImage: "arrow.clockwise") }
                .disabled(model.isBusy)
            if let w = model.working {
                ProgressView(value: Double(model.progress.done), total: Double(max(model.progress.total, 1))).frame(width: 160)
                Text("\(w) \(model.progress.done) / \(model.progress.total)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            } else if model.scanning {
                ProgressView().controlSize(.small)
                Text(model.reading > 0 ? "曲の情報を読んでいます… あと \(model.reading) 曲" : "調べています…").font(.caption).foregroundStyle(.secondary)
            } else if let r = model.result {
                Text(r).font(.caption).foregroundStyle(model.failures.isEmpty ? Color.secondary : Color.red).lineLimit(2)
                if !model.failures.isEmpty { Button("くわしく") { showFailures = true }.controlSize(.small) }
            }
            Spacer()
            if model.working != nil {
                Button("中止") { model.stop() }.disabled(model.progress.total == 0)
            } else if tab == .copy {
                let jobs = model.jobs(mode), problem = model.problem(mode)
                VStack(alignment: .trailing, spacing: 1) {
                    Text("コピーするのは \(jobs.count) 曲・\(UsbModel.bytes(jobs.reduce(0) { $0 + $1.size }))")
                    if !model.scanning, let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
                }
                Button(mode == .replaceAll && !model.files.isEmpty ? "消して入れ直す…" : "コピーする") {
                    if mode == .replaceAll, !model.files.isEmpty { ask = .replace } else { model.start(mode) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isBusy || problem != nil)
            } else {
                let n = model.files.filter(\.checked)
                Text("選択 \(n.count) 曲・\(UsbModel.bytes(n.reduce(0) { $0 + $1.size }))").foregroundStyle(.secondary)
                Button("選んだ曲を削除…", role: .destructive) { ask = .deleteChecked }
                    .disabled(n.isEmpty || model.isBusy)
                Button("全部削除…", role: .destructive) { ask = .deleteAll }
                    .disabled(model.files.isEmpty || model.isBusy)
            }
        }
    }

    private var waiting: some View {
        ProgressView(model.reading > 0 ? "曲の情報を読んでいます… あと \(model.reading) 曲" : "調べています…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func message(_ title: String, _ sub: String?) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "car").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text(title).foregroundStyle(.secondary)
            if let sub { Text(sub).font(.caption).foregroundStyle(.tertiary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// チェック（一部だけ選ばれているときは −）
private struct CheckMark: View {
    let on: Bool
    var mixed = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: mixed ? "minus.square.fill" : on ? "checkmark.square.fill" : "square")
                .foregroundStyle(on || mixed ? Color.accentColor : Color.secondary)
                .font(.title3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mixed ? "一部を選択" : on ? "選択中" : "未選択")
    }
}

private struct SongRow: View {
    let song: UsbSong
    let model: UsbModel

    var body: some View {
        HStack(spacing: 10) {
            CheckMark(on: song.picked) { model.pick([song], !song.picked) }
            VStack(alignment: .leading, spacing: 2) {
                Text(song.fileBase).lineLimit(1).foregroundStyle(song.picked ? .primary : .secondary)
                if !song.fixes.isEmpty {
                    Text("直す文字: " + song.fixes.joined(separator: "、")).font(.caption).foregroundStyle(song.remaining.isEmpty ? Color.secondary : Color.orange).lineLimit(1)
                }
                if case .failed(let e) = song.state { Text(e).font(.caption).foregroundStyle(.red).lineLimit(2) }
            }
            Spacer(minLength: 0)
            status.font(.caption)
            Text(UsbModel.bytes(song.size)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .contentShape(Rectangle())
        .help("USB での名前: " + song.targetPath)
    }

    @ViewBuilder private var status: some View {
        switch song.state {
        case .new: EmptyView()
        case .update: Text("USB のほうが古い").foregroundStyle(.blue)
        case .same: Label("USB にあり", systemImage: "checkmark").foregroundStyle(.secondary)
        case .clash: Text("USB で同じ名前になる曲がある").foregroundStyle(.red)
        case .copying: ProgressView().controlSize(.small)
        case .done: Label("コピーしました", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Text("失敗").foregroundStyle(.red)
        }
    }
}

private struct FileRow: View {
    let file: UsbFile
    var body: some View {
        HStack(spacing: 10) {
            CheckMark(on: file.checked) { file.checked.toggle() }
            Text(file.name).lineLimit(1)
            Spacer(minLength: 0)
            if !file.inLibrary { Text("USB にだけある").font(.caption).foregroundStyle(.orange) }
            Text(UsbModel.bytes(file.size)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .contentShape(Rectangle())
    }
}
