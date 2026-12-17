import MoongateStream
import SwiftUI

/// The same editor is used by Settings, first launch, and the add sheet.
struct SubtitleServiceEditor: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("stream.lastService") private var recent = StreamTranslation.deepSeek.rawValue
    @State private var draft: SubtitleEndpoint
    @State private var saved: SubtitleEndpoint?
    @State private var key = ""
    @State private var choices: [String] = []
    @State private var message: String?
    @State private var testing = false
    @State private var removing = false
    @State private var working = false
    @State private var task: Task<Void, Never>?
    let onSave: (StreamTranslation) -> Void
    let editorTitle: String

    init(service: StreamTranslation? = nil, title: String = "在线翻译", onSave: @escaping (StreamTranslation) -> Void = { _ in }) {
        let last = UserDefaults.standard.string(forKey: "stream.lastService") ?? ""
        let initial = service ?? StreamTranslation(rawValue: last) ?? .deepSeek
        let saved = PhoneKey.saved(initial)
        _draft = State(initialValue: saved ?? initial.preset ?? StreamTranslation.deepSeek.preset!)
        _saved = State(initialValue: saved)
        self.onSave = onSave
        self.editorTitle = title
    }

    private var reusesKey: Bool {
        guard let saved, let url = try? saved.url() else { return false }
        return (try? draft.url()) == url
    }

    private var canAuthenticate: Bool {
        reusesKey || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Form {
            Section {
                Picker("接口格式", selection: Binding(get: { draft.service }, set: select)) {
                    ForEach(StreamTranslation.allCases.filter(\.isCloud), id: \.self) { service in
                        Text(service.rawValue).tag(service)
                    }
                }
                LabeledContent("服务地址") {
                    TextField("https://", text: $draft.address, axis: .vertical)
                        .keyboardType(.URL).multilineTextAlignment(.trailing)
                        .lineLimit(1...4)
                }
                LabeledContent("模型") {
                    TextField("模型 ID", text: $draft.model, axis: .vertical)
                        .multilineTextAlignment(.trailing).lineLimit(1...3)
                }
                if let preset = draft.service.preset, draft.address != preset.address || draft.model != preset.model {
                    Button("恢复推荐地址和模型") { draft = preset; key = "" }
                }
            } footer: {
                Text(guidance)
            }
            Section {
                SecureField(reusesKey ? "已保存，可替换" : "粘贴 API 密钥", text: $key)
                    // A service token must not trigger a website password save.
                    .textContentType(.oneTimeCode)
                    .privacySensitive()
                if !choices.isEmpty {
                    Picker("可用模型", selection: $draft.model) {
                        if !choices.contains(draft.model) { Text(draft.model).tag(draft.model) }
                        ForEach(choices, id: \.self) { Text($0).tag($0) }
                    }
                }
                Button("获取模型列表", systemImage: "list.bullet") { perform(sample: false) }
                    .disabled(!canAuthenticate)
                Button("测试翻译", systemImage: "character.bubble") { testing = true }
                    .disabled(!canAuthenticate || draft.model.isEmpty)
            } header: {
                Text("API 密钥")
            } footer: {
                Text("请粘贴服务商提供的密钥。仅存于本机钥匙串，使用前请核对地址。")
            }
            if working {
                Section { HStack { ProgressView(); Text("正在连接…") } }
            }
            if let message {
                Section { Text(message).font(.callout).textSelection(.enabled) }
            }
            if saved != nil {
                Section {
                    Button("移除该服务的密钥", role: .destructive) { removing = true }
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .disabled(working)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .navigationTitle(editorTitle)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存", role: .confirm) { save() }
                    .disabled(working || !canAuthenticate || draft.model.isEmpty)
            }
        }
        .alert("测试可能产生费用", isPresented: $testing) {
            Button("取消", role: .cancel) {}
            Button("发送一次") { perform(sample: true) }
        } message: {
            Text("将向 \(draft.origin) 发送一句“Hello, world!”，使用 \(draft.model) 翻译。")
        }
        .confirmationDialog("移除 \(draft.service.rawValue) 的配置和密钥？", isPresented: $removing, titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                do {
                    try PhoneKey.remove(draft.service)
                    select(draft.service)
                    message = "已移除。使用该服务的视频会保留。"
                } catch { report(error) }
            }
        }
        .onChange(of: draft.address) { _, _ in
            // Changing the destination also invalidates a pasted, unsaved key.
            key = ""
            choices = []
            message = nil
        }
        .onChange(of: key) { _, _ in choices = [] }
        .onChange(of: draft.model) { _, _ in message = nil }
        .onDisappear { task?.cancel(); key = "" }
    }

    private var guidance: String {
        switch draft.service {
        case .anthropic: "兼容 Anthropic Messages。"
        case .responses: "兼容 OpenAI Responses。"
        case .openAI: "兼容 OpenAI Chat Completions。"
        default: draft.address == draft.service.preset?.address && draft.model == draft.service.preset?.model ? "已填入推荐设置。" : "请核对自定义服务地址。"
        }
    }

    private func select(_ service: StreamTranslation) {
        guard let preset = service.preset else { return }
        saved = PhoneKey.saved(service)
        draft = saved ?? preset
        key = ""
        message = nil
        choices = []
    }

    private func save() {
        do {
            try PhoneKey.save(draft, key: key)
            recent = draft.service.rawValue
            onSave(draft.service)
            dismiss()
        } catch { report(error) }
    }

    private func perform(sample: Bool) {
        guard !working else { return }
        working = true
        message = nil
        task = Task {
            defer { working = false }
            do {
                if sample {
                    let answer = try await PhoneKey.sample(draft, key: key)
                    message = "已连接，测试译文为“\(answer)”"
                } else {
                    choices = try await PhoneKey.models(draft, key: key)
                    message = "已获取 \(choices.count) 个模型，可在上方列表中选择。"
                }
            } catch { report(error) }
        }
    }

    private func report(_ error: Error) {
        message = (error as? SubtitleEndpoint.Problem)?.errorDescription ?? "无法连接，请检查网络与服务地址。也可以手动填写模型 ID。"
    }
}

struct SubtitleServiceRow: View {
    @State private var names: [String] = []
    var body: some View {
        NavigationLink {
            SubtitleServiceEditor()
        } label: {
            LabeledContent("在线翻译", value: names.isEmpty ? "设置 API" : names.joined(separator: "、"))
        }
        .onAppear {
            names = StreamTranslation.allCases.filter { PhoneKey.saved($0) != nil }.map(\.rawValue)
        }
    }
}
