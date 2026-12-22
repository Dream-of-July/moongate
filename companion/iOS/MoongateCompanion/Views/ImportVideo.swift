import PhoneWhisper
import MoongateRemoteCore
import MoongateStream
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A video picked from Photos, moved out of the picker's own temporary file
/// (gone once this returns) until the import has made its copy.
struct PickedVideo: Transferable {
    let url: URL
    static let folder = URL.temporaryDirectory.appending(path: "phone-import-pick", directoryHint: .isDirectory)

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            // One pick at a time: what an earlier, abandoned pick left goes.
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let kept = folder.appending(path: received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: kept)
            return PickedVideo(url: kept)
        }
    }
}

/// The other way into 添加视频: a video already on this phone.
struct ImportEntrySection: View {
    @Environment(AppModel.self) private var model
    let picked: (URL) -> Void
    @State private var photo: PhotosPickerItem?
    @State private var choosingFile = false
    @State private var loading = false
    @State private var problem: String?

    private var occupied: Bool { model.videoImport.occupied }

    var body: some View {
        Section {
            PhotosPicker(selection: $photo, matching: .videos, preferredItemEncoding: .current) {
                HStack {
                    Label("从照片选取", systemImage: "photo.on.rectangle")
                    Spacer()
                    if loading { ProgressView() }
                }
            }
            Button("从文件选取", systemImage: "folder") { choosingFile = true }
        } header: {
            Text("本机视频")
        } footer: {
            if occupied { Text("上一个视频还在导入，可在“任务”中查看。") }
            else if let problem { Text(problem) }
        }
        .disabled(loading || occupied)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.mpeg4Movie, .quickTimeMovie, UTType("com.apple.m4v-video") ?? .movie]) { result in
            problem = nil
            switch result {
            case .success(let url): picked(url)
            case .failure: problem = "无法读取视频，请重新选择。"
            }
        }
        .task(id: photo) {
            guard let photo else { return }
            loading = true
            problem = nil
            defer { loading = false }
            do {
                guard let video = try await photo.loadTransferable(type: PickedVideo.self) else { throw CocoaError(.fileReadUnknown) }
                guard !Task.isCancelled else { return }
                self.photo = nil
                picked(video.url)
            } catch {
                guard !Task.isCancelled else { return }
                self.photo = nil
                problem = "无法读取视频，请检查网络和储存空间后重试。"
            }
        }
    }
}

/// Where the picked video is transcribed and what becomes of its subtitles.
/// Nothing is sent from here: anything that may cost money asks again first.
struct ImportOptionsPage: View {
    @Environment(AppModel.self) private var model
    @AppStorage("speechLocale") private var language = "en-US"
    @AppStorage(SpeechJobs.preference) private var engine = ""
    let url: URL
    let started: () -> Void
    @State private var translation: StreamTranslation = .automatic
    @State private var services: [StreamTranslation] = []
    @State private var speech: PhoneSpeechEndpoint?

    private var macReady: Bool {
        if case .ready = model.uploadTarget { return true }
        return false
    }
    private var whisperReady: Bool {
        guard let chosen = SpeechModel(rawValue: engine) else { return false }
        return SpeechJobs.shared.readiness(of: chosen, language: language) == .ready
    }
    /// 自动 with a Mac at hand hands everything to the Mac's own settings.
    private var usesPhone: Bool {
        let place = model.videoImport.location
        return place == .phone || place == .automatic && !macReady
    }
    private var canStart: Bool {
        guard !model.videoImport.occupied else { return false }
        switch model.videoImport.location {
        case .mac: return macReady
        case .cloud: return speech != nil
        case .automatic, .phone: return !usesPhone || whisperReady
        }
    }

    var body: some View {
        @Bindable var job = model.videoImport
        Form {
            Section {
                Text(url.deletingPathExtension().lastPathComponent).lineLimit(3)
            }
            Section {
                Picker("转写位置", selection: $job.location) {
                    ForEach(PhoneImportLocation.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if job.location == .cloud {
                    NavigationLink { SpeechServiceEditor() } label: {
                        LabeledContent("识别服务", value: speech?.model ?? "未设置")
                    }
                }
                if usesPhone {
                    SpeechLanguagePicker(language: $language)
                    NavigationLink { SpeechModelPicker(whisperOnly: true) } label: {
                        LabeledContent("识别模型", value: modelName)
                    }
                }
            } footer: { Text(placeNote) }
            if job.location == .cloud || usesPhone {
                Section {
                    Picker("翻译", selection: $translation) {
                        ForEach([StreamTranslation.original, .automatic, .local, .appleIntelligence], id: \.self) {
                            Text($0.rawValue).tag($0)
                        }
                        if !services.isEmpty {
                            Section("API 服务") { ForEach(services, id: \.self) { Text($0.rawValue).tag($0) } }
                        }
                    }
                } footer: {
                    if translation.isCloud { Text("发送字幕前会再次确认，可能产生费用。") }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("导入视频")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("导入", role: .confirm) {
                    model.videoImport.start(url, translation: translation)
                    started()
                }
                .disabled(!canStart)
            }
        }
        .onAppear {
            // Back from either editor: read again what was saved.
            speech = PhoneKey.speechService()?.endpoint
            services = StreamTranslation.allCases.filter { $0.isCloud && PhoneKey.saved($0) != nil }
        }
    }

    private var modelName: String {
        guard let chosen = SpeechModel(rawValue: engine) else { return "未选择" }
        let state = SpeechJobs.shared.readiness(of: chosen, language: language)
        return state == .ready ? chosen.name : "\(chosen.name) · \(state.text)"
    }

    private var placeNote: String {
        switch model.videoImport.location {
        case .automatic where macReady: return "Mac 已连接，将由 Mac 转写和翻译。"
        case .automatic: return whisperReady ? "Mac 未连接，将在这台 iPhone 上转写。" : "Mac 未连接。请先选择并下载一个识别模型。"
        case .mac:
            switch model.uploadTarget {
            case .ready: return "视频会上传到 Mac，按 Mac 上的设置转写和翻译。"
            case .offline: return "Mac 未连接，请连接后再导入。"
            case .unsupported: return "这台 Mac 不支持接收视频，请更新后重试。"
            }
        case .phone: return whisperReady ? "视频和声音不会离开这台 iPhone。" : "请先选择并下载一个识别模型。"
        case .cloud:
            guard let speech else { return "请先设置云端语音识别服务。" }
            return "音频会分段发送到 \(speech.url.host() ?? "所选服务")，开始前会再次确认，可能产生费用。"
        }
    }
}

/// The service that turns speech into text, kept apart from the translation
/// ones: a key saved for one is never used for the other.
struct SpeechServiceEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    @State private var name: String
    @State private var key = ""
    @State private var saved: PhoneSpeechEndpoint?
    @State private var message: String?
    @State private var removing = false

    init() {
        let endpoint = PhoneKey.speechService()?.endpoint
        _saved = State(initialValue: endpoint)
        _address = State(initialValue: endpoint?.url.absoluteString ?? "https://api.openai.com/v1")
        _name = State(initialValue: endpoint?.model ?? "whisper-1")
    }

    private var reusesKey: Bool {
        guard let saved else { return false }
        return (try? PhoneSpeechEndpoint(address: address, model: name))?.url == saved.url
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("服务地址") {
                    TextField("https://", text: $address, axis: .vertical)
                        .keyboardType(.URL).multilineTextAlignment(.trailing).lineLimit(1...4)
                }
                LabeledContent("模型") {
                    TextField("模型 ID", text: $name, axis: .vertical)
                        .multilineTextAlignment(.trailing).lineLimit(1...3)
                }
            } footer: { Text("兼容 OpenAI 语音转写接口。") }
            Section {
                SecureField(reusesKey ? "已保存，可替换" : "粘贴 API 密钥", text: $key)
                    // A service token must not trigger a website password save.
                    .textContentType(.oneTimeCode)
                    .privacySensitive()
            } header: { Text("API 密钥") } footer: {
                Text(message ?? "仅存于本机钥匙串，使用前请核对地址。")
            }
            if saved != nil {
                Button("移除语音识别服务", role: .destructive) { removing = true }
                    .frame(maxWidth: .infinity)
            }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .navigationTitle("云端语音识别")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存", role: .confirm) {
                    do {
                        try PhoneKey.saveSpeech(address: address, model: name, key: key)
                        dismiss()
                    } catch { report(error) }
                }
                .disabled(name.isEmpty || !reusesKey && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .confirmationDialog("移除语音识别服务和密钥？", isPresented: $removing, titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                do { try PhoneKey.removeSpeech(); saved = nil; key = "" } catch { report(error) }
            }
        }
        // A pasted key belongs to the address it was pasted for.
        .onChange(of: address) { key = ""; message = nil }
        .onDisappear { key = "" }
    }

    private func report(_ error: Error) {
        message = (error as? SubtitleEndpoint.Problem)?.errorDescription ?? "未能保存，请解锁设备后重试。"
    }
}

/// An import in 任务: how far it is, the question before anything that may
/// cost money, and the way out when it stops.
struct ImportRow: View {
    @Environment(AppModel.self) private var model
    @State private var asking: PhoneVideoImport.Offer?

    private var job: PhoneVideoImport { model.videoImport }
    private var offer: PhoneVideoImport.Offer? {
        if case .needsConfirmation(let offer) = job.state { return offer }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if job.video.flatMap({ model.item($0.id) }) == nil {
                    Image(systemName: "film").frame(width: 52, height: 44)
                        .background(.quaternary, in: .rect(cornerRadius: 8))
                        .accessibilityHidden(true)
                }
                TransferLabel(title: job.title, status: status, itemID: job.video?.id)
                    .accessibilityValue("本机")
                control
            }
            if offer != nil {
                HStack(spacing: 10) {
                    Button("查看并确认") { asking = offer }
                        .buttonStyle(ActionCapsuleStyle(kind: .prominent, compact: true))
                    Button("取消") { job.cancel() }
                        .buttonStyle(ActionCapsuleStyle(kind: .plain, compact: true))
                }
            } else if job.canRelocate, job.route == .mac, case .failed = job.state {
                Button("改在这台 iPhone 上转写") { job.retry(at: .phone) }
                    .buttonStyle(ActionCapsuleStyle(kind: .plain, compact: true))
            }
        }
        .padding(.vertical, 4)
        .swipeActions {
            if !job.busy, offer == nil { Button("清除", systemImage: "xmark") { model.clearImport() } }
        }
        // Asked as soon as it is known while this list is open.
        .onChange(of: offer) { _, now in asking = now }
        .alert("这次可能产生费用", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { offer in
            Button("取消", role: .cancel) {}
            Button("确认") { job.confirm(offer) }
        } message: { Text(Self.words($0)) }
    }

    @ViewBuilder private var control: some View {
        if job.busy {
            StopTransfer(fraction: job.fraction, label: "停止导入") { job.cancel() }
        } else if job.canRetry {
            Button("重试", systemImage: "arrow.clockwise") {
                // A new pairing is a new destination, not the same request.
                if job.state == .failed(.pairingChanged), job.canRelocate { job.retry(at: .mac) } else { job.retry() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .frame(width: ControlMetrics.height, height: ControlMetrics.height)
        } else if offer == nil {
            Image(systemName: "checkmark.circle").font(.title2).foregroundStyle(.secondary)
                .frame(width: ControlMetrics.height).accessibilityHidden(true)
        }
    }

    private static func words(_ offer: PhoneVideoImport.Offer) -> String {
        guard case .mac(let plan) = offer.kind else { return offer.message }
        return offer.message + "\n" + plan.steps.map(RemoteWording.paidStep).joined(separator: "、")
    }

    private var status: String { job.statusLine }
}

extension PhoneVideoImport {
    /// Working, or waiting for an answer: another pick has to wait.
    var occupied: Bool {
        if case .needsConfirmation = state { return true }
        return busy
    }
    var visible: Bool { state != .idle }
    /// Waiting for the person: a question, or a failure they can act on.
    var stopped: Bool {
        switch state {
        case .needsConfirmation, .failed: true
        default: false
        }
    }

    var fraction: Double? {
        switch state {
        case .copying(let part), .uploading(let part), .transcribing(let part), .extracting(let part),
             .recognizing(let part), .translating(let part): part
        default: nil
        }
    }

    var statusLine: String {
        let percent = fraction.map { " · " + $0.formatted(.percent.precision(.fractionLength(0))) } ?? ""
        switch state {
        case .idle: return ""
        case .copying: return "正在拷贝" + percent
        case .validating: return "正在检查视频"
        case .uploading: return "正在上传到 Mac" + percent
        case .waitingForMac: return "等待 Mac 导入"
        case .needsConfirmation: return "等你确认"
        case .transcribing: return "转写中" + percent
        case .extracting, .recognizing: return "云端识别中" + percent
        case .translating: return "翻译中" + percent
        case .sentToMac: return "已导入 Mac"
        case .completed: return "已导入"
        case .failed(let error): return error.localizedDescription
        case .cancelled: return video == nil ? "已取消" : "已取消，视频已留在本机"
        }
    }
}

extension AppModel {
    /// The recogniser reports the same work as the import's own row.
    var showsSpeechRow: Bool {
        let speech = SpeechJobs.shared
        guard speech.visible else { return false }
        return !(videoImport.visible && speech.itemID != nil && speech.itemID == videoImport.video?.id)
    }

    func clearImport() {
        let id = videoImport.video?.id
        videoImport.clear()
        guard !videoImport.visible else { return }
        let speech = SpeechJobs.shared
        if !speech.busy, let id, speech.itemID == id { speech.dismissResult() }
    }
}

/// A locked or suspended phone would drop an upload or a recognition half way.
/// The screen stays on while an import works, and a quick trip to another app
/// leaves it going for as long as the system allows.
struct ImportStaysAwake: ViewModifier {
    let busy: Bool
    @State private var hold = Hold()

    func body(content: Content) -> some View {
        content.onChange(of: busy, initial: true) { hold.set(busy) }
    }

    @MainActor private final class Hold {
        private var on = false
        private var background: UIBackgroundTaskIdentifier = .invalid

        func set(_ hold: Bool) {
            guard hold != on else { return }
            on = hold
            ScreenAwake.hold(hold)
            if hold {
                background = UIApplication.shared.beginBackgroundTask(withName: "导入视频") { [weak self] in
                    MainActor.assumeIsolated { self?.endBackground() }
                }
            } else { endBackground() }
        }

        private func endBackground() {
            guard background != .invalid else { return }
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
    }
}
