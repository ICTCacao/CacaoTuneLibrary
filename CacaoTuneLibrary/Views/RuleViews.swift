import SwiftUI

/// 「整理の決まり」の欄。チェックした決まりをまとめて、または ▶ で 1 つだけかける
struct RulePanel: View {
    let model: RenameModel
    @Bindable var store: RuleStore
    @Binding var editing: CleanRule?
    let findPhrases: () -> Void
    @State private var deleting: CleanRule?

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("整理の決まり").font(.headline)
                Spacer()
                Menu {
                    Button("新しい決まり…") { editing = CleanRule(name: "", pattern: "", channel: model.scope, enabled: true) }
                    Button("消した最初の決まりを足し直す") { store.restoreDefaults() }
                } label: { Image(systemName: "plus") }
                    .menuStyle(.borderlessButton).fixedSize()
            }
            .padding(10)

            Button(action: findPhrases) {
                Label("よく付いている語を探す…", systemImage: "text.magnifyingglass").frame(maxWidth: .infinity)
            }
            .disabled(model.items.isEmpty)
            .padding(.horizontal, 10).padding(.bottom, 8)
            .help("「EMO音」のように、チャンネルの多くの曲に付いている語を見つけて削除する（対象のチャンネルを選んでおくと、そこだけ）")

            List {
                ForEach($store.rules) { $rule in
                    row($rule)
                }
                .onMove { store.rules.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.plain)

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Toggle("余った空白・区切り（｜ など）も片づける", isOn: $model.tidyUp).font(.caption)
                Button {
                    model.runEnabledRules()
                } label: { Text("チェックした決まりを実行").frame(maxWidth: .infinity) }
                    .disabled(!store.rules.contains(where: \.enabled) || model.items.isEmpty)
                Text("上から順にかかります。ドラッグで並べ替え、ダブルクリックで編集。")
                    .font(.caption2).foregroundStyle(.secondary)
                if let e = store.saveError { Text(e).font(.caption).foregroundStyle(.red) }
            }
            .padding(10)
        }
        .confirmationDialog("決まり「\(deleting?.name ?? "")」を消しますか？", isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("消す", role: .destructive) {
                if let d = deleting { store.rules.removeAll { $0.id == d.id } }
            }
        }
    }

    private func row(_ rule: Binding<CleanRule>) -> some View {
        let r = rule.wrappedValue
        let outOfScope = !model.scope.isEmpty && !r.applies(to: model.scope)
        return HStack(spacing: 6) {
            Toggle("", isOn: rule.enabled).labelsHidden()
            VStack(alignment: .leading, spacing: 1) {
                Text(r.name).lineLimit(2)
                Text(r.channel.isEmpty ? r.pattern : "\(r.channel) だけ")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { editing = r }
            .help(r.pattern)
            Button { model.run([r]) } label: { Image(systemName: "play.fill") }
                .buttonStyle(.borderless)
                .disabled(outOfScope || model.items.isEmpty)
                .help("この決まりだけ実行")
        }
        .opacity(outOfScope ? 0.45 : 1)
        .contextMenu {
            Button("この決まりだけ実行") { model.run([r]) }.disabled(outOfScope)
            Button("編集…") { editing = r }
            Button("検索・置換の欄に入れる") {
                model.search = r.pattern
                model.replacement = r.replacement
                model.useRegex = true
                model.ignoreCase = r.ignoreCase
            }
            Divider()
            Button("消す…", role: .destructive) { deleting = r }
        }
    }
}

/// 決まりを作る・直す
struct RuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: CleanRule
    let model: RenameModel
    let store: RuleStore

    private var problem: String? {
        if rule.pattern.isEmpty { return nil }
        do {
            let re = try rule.regex()
            return re.firstMatch(in: "", range: NSRange(location: 0, length: 0)) == nil ? nil : "何もないところにも当てはまる式です"
        } catch { return "正規表現が読めません" }
    }

    /// 当てはまる曲（元 → 新）を数曲
    private var preview: [(String, String)] {
        guard problem == nil, !rule.pattern.isEmpty, let re = try? rule.regex() else { return [] }
        var out: [(String, String)] = []
        for i in model.items where rule.applies(to: i.channel) && (model.scope.isEmpty || i.channel == model.scope) {
            let n = NameCleaner.apply([(rule, re)], to: i.newBase, channel: i.channel, tidyUp: model.tidyUp)
            if n != i.newBase { out.append((i.newBase, n)) }
            if out.count == 4 { break }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("整理の決まり").font(.headline)
            Form {
                TextField("名前", text: $rule.name, prompt: Text("例: 【】を中身ごと削除"))
                TextField("探すもの（正規表現）", text: $rule.pattern, prompt: Text("例: 【[^【】]*】")).font(.body.monospaced())
                TextField("置き換え（空なら削除）", text: $rule.replacement)
                Toggle("大文字小文字を区別しない", isOn: $rule.ignoreCase)
                Picker("使うチャンネル", selection: $rule.channel) {
                    Text("すべて").tag("")
                    ForEach(channelChoices, id: \.self) { Text($0).tag($0) }
                }
            }
            GroupBox("試すとこうなります") {
                VStack(alignment: .leading, spacing: 6) {
                    if let problem { Text(problem).foregroundStyle(.red) }
                    else if preview.isEmpty { Text("当てはまる曲はありません").foregroundStyle(.secondary) }
                    ForEach(preview.indices, id: \.self) { n in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(preview[n].0).foregroundStyle(.secondary)
                            Text("→ " + preview[n].1)
                        }
                        .lineLimit(1).font(.caption)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 130, alignment: .topLeading)
                .padding(4)
            }
            HStack {
                Spacer()
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    var r = rule
                    r.pattern = r.pattern.precomposedStringWithCanonicalMapping
                    if r.name.trimmingCharacters(in: .whitespaces).isEmpty { r.name = r.pattern }
                    if let i = store.rules.firstIndex(where: { $0.id == r.id }) { store.rules[i] = r } else { store.addOnTop([r]) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(rule.pattern.isEmpty || problem != nil)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private var channelChoices: [String] {
        var c = model.channels.filter { !$0.isEmpty }
        if !rule.channel.isEmpty, !c.contains(rule.channel) { c.append(rule.channel) }
        return c
    }
}

struct PhraseList: Identifiable {
    let id = UUID()
    let items: [CommonPhrase]
}

/// 見つけた「よく付いている語」から、消すものを選ぶ
struct PhraseSheet: View {
    @Environment(\.dismiss) private var dismiss
    let phrases: [CommonPhrase]
    let model: RenameModel
    let store: RuleStore
    @State private var picked: Set<String>
    @State private var keepAsRule = true

    init(phrases: [CommonPhrase], model: RenameModel, store: RuleStore) {
        self.phrases = phrases
        self.model = model
        self.store = store
        _picked = State(initialValue: Set(phrases.filter(\.isLikely).map(\.id)))
    }

    private var channels: [String] {
        phrases.reduce(into: []) { if $0.last != $1.channel { $0.append($1.channel) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("よく付いている語").font(.headline)
            Text("多くの曲名に付いている語です。消すものにチェックを付けてください。半分以上の曲に付いている語には、最初からチェックが付いています。")
                .font(.caption).foregroundStyle(.secondary)
            if phrases.isEmpty {
                Text("よく付いている語は見つかりませんでした").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(channels, id: \.self) { ch in
                        Section(RenameModel.label(for: ch)) {
                            ForEach(phrases.filter { $0.channel == ch }) { p in
                                Toggle(isOn: .init(get: { picked.contains(p.id) }, set: { if $0 { picked.insert(p.id) } else { picked.remove(p.id) } })) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack {
                                            Text(p.text)
                                            Text("\(p.count) / \(p.total) 曲").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                        }
                                        Text("例: \(p.example)").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Toggle("整理の決まりにも登録する（新しく保存した曲にも、次から使える）", isOn: $keepAsRule)
            HStack {
                Text("ファイルは「更新」を押すまで変わりません").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("\(picked.count) 個の語を削除") {
                    // 長い語から先に消す（短い語が長い語の一部のとき、残りかすを出さない）
                    let rules = phrases.filter { picked.contains($0.id) }.sorted { $0.text.count > $1.text.count }.map(\.rule)
                    if keepAsRule { store.addOnTop(rules) }
                    model.run(rules)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 620, height: 560)
    }
}
