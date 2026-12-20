import MoongateStream
import Speech
import PhoneWhisper
import SwiftUI
import Translation

struct SpeechLanguagePicker: View {
    @Binding var language: String
    private let languages = ["en-US", "ja-JP", "ko-KR", "zh-CN", "fr-FR", "de-DE", "es-ES", "it-IT", "pt-BR"]

    var body: some View {
        Picker("视频语言", selection: Binding(get: { language }, set: { next in
            guard next != language else { return }
            SpeechJobs.shared.noteSpeechSelectionChange()
            language = next
        })) {
            ForEach(languages, id: \.self) { id in
                Text(Locale.current.localizedString(forIdentifier: id) ?? id).tag(id)
            }
        }
    }
}

struct PhoneSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage("speechLocale") private var language = "en-US"
    @AppStorage("localSpeech") private var enabled = false
    @AppStorage(SpeechJobs.preference) private var engine = ""
    @State private var status: AssetInventory.Status?
    @State private var speechInstall = SpeechAssetInstallGate()
    @State private var speechMessage: String?
    @State private var message: String?
    @State private var install: TranslationSession.Configuration?
    @State private var guide = false
    @State private var translated = false

    private struct SpeechProbe: Equatable {
        let language: String
        let engine: String
    }

    private struct SpeechProbeTask: Equatable {
        let selection: SpeechProbe
        let installing: Bool
    }

    private var installing: Bool { speechInstall.ticket != nil }
    private var usesSystemSpeech: Bool { SpeechModel(rawValue: engine) == nil }
    private var speechProbe: SpeechProbe { .init(language: language, engine: engine) }
    private var speechModelName: String {
        if let selected = SpeechModel(rawValue: engine) { return selected.name }
        return status == .unsupported ? "选择 Whisper" : "系统识别"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if model.pairing == nil {
                        NavigationLink { PairingView() } label: { Label("连接 Mac", systemImage: "laptopcomputer") }
                    } else {
                        LabeledContent("Mac", value: model.isOnline ? "已连接" : "未连接")
                    }
                }
                Section {
                    SpeechLanguagePicker(language: $language)
                        .disabled(installing || engine == SpeechModel.english.rawValue)
                    NavigationLink { SpeechModelPicker() } label: {
                        LabeledContent("识别模型", value: speechModelName)
                    }
                    .disabled(installing)
                    if let model = SpeechModel(rawValue: engine) {
                        if SpeechJobs.shared.downloading == model {
                            HStack { Text("正在下载 \(model.name)"); Spacer(); ProgressView() }
                                .accessibilityElement(children: .combine)
                                .accessibilityValue((SpeechJobs.shared.fraction ?? 0).formatted(.percent))
                        } else if SpeechJobs.shared.installed.contains(model) {
                            Toggle("直链无字幕时自动识别", isOn: $enabled)
                                .tint(.green)
                        } else {
                            Button("下载 \(model.name)") { SpeechJobs.shared.downloadAsset(model) }
                                .disabled(SpeechJobs.shared.busy)
                        }
                    } else if installing || status == nil || status == .downloading {
                        HStack { Text(status == nil ? "正在检查语音模型" : "正在下载语音模型"); Spacer(); ProgressView() }
                    } else if status == .installed {
                        Toggle("直链无字幕时自动识别", isOn: $enabled)
                            .tint(.green)
                    } else if status == .supported {
                        Button("下载语音模型", systemImage: "arrow.down.circle") {
                            if speechInstall.begin(language: language) != nil { speechMessage = nil }
                        }
                    } else {
                        Text("系统识别不可用，可选 Whisper").foregroundStyle(.secondary)
                    }
                    if !language.hasPrefix("zh") {
                        Button("中文翻译包", systemImage: translated ? "checkmark.circle" : "arrow.down.circle") {
                            install = .init(source: .init(identifier: language), target: .init(identifier: "zh-Hans"))
                        }
                        .disabled(translated)
                        .accessibilityValue(translated ? "已下载" : "未下载")
                        .task(id: language) {
                            translated = false
                            let choice = language
                            let status = await LanguageAvailability().status(from: .init(identifier: choice), to: .init(identifier: "zh-Hans"))
                            if !Task.isCancelled, language == choice { translated = status == .installed }
                        }
                    }
                } header: { Text("本机字幕") } footer: {
                    if let speechMessage { Text(speechMessage) }
                    if let selected = SpeechModel(rawValue: engine),
                       let error = SpeechJobs.shared.modelError(for: selected) { Text(error) }
                    if let message { Text(message) }
                }
                .task(id: SpeechProbeTask(selection: speechProbe, installing: installing)) { [probe = speechProbe] in
                    guard currentSpeechProbe(probe) else { return }
                    status = nil
                    repeat {
                        await checkSpeechStatus(probe)
                        if status != .downloading { return }
                        try? await Task.sleep(for: .seconds(2))
                    } while !Task.isCancelled
                }
                .task(id: speechInstall.ticket?.id) { [ticket = speechInstall.ticket] in
                    guard let ticket else { return }
                    await installSpeechAsset(ticket)
                }
                .translationTask(install) { session in
                    do {
                        try await session.prepareTranslation()
                        translated = true; message = nil
                    } catch { message = "未能准备翻译包，请检查语言支持和网络。" }
                    install = nil
                }
                Section {
                    SubtitleServiceRow()
                }
                Section {
                    Button("新手指南", systemImage: "book") { guide = true }
                }
            }
            .sheet(isPresented: $guide) { WelcomeGuide(add: nil) }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(role: .close) { close() } }
            }
        }
        .tint(.primary)
        .onChange(of: speechProbe) { _, next in
            if !usesSystemSpeech || speechInstall.ticket?.language != next.language { speechInstall.revoke() }
            speechMessage = nil
        }
        .onChange(of: model.pairing != nil) { _, paired in if paired { close() } }
        .onDisappear { speechInstall.revoke() }
    }

    private func close() {
        speechInstall.revoke()
        dismiss()
    }

    private func currentSpeechProbe(_ probe: SpeechProbe) -> Bool {
        !Task.isCancelled && usesSystemSpeech && !installing && speechProbe == probe
    }

    private func checkSpeechStatus(_ probe: SpeechProbe) async {
        guard currentSpeechProbe(probe) else { return }
        guard SpeechTranscriber.isAvailable else { status = .unsupported; return }
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .init(identifier: probe.language))
        guard currentSpeechProbe(probe) else { return }
        guard let locale else { status = .unsupported; return }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let observed = await AssetInventory.status(forModules: [module])
        guard currentSpeechProbe(probe) else { return }
        status = observed
    }

    private func ownsSpeechInstall(_ ticket: SpeechAssetInstallGate.Ticket) -> Bool {
        usesSystemSpeech && speechInstall.owns(ticket, language: language, cancelled: Task.isCancelled)
    }

    private func installSpeechAsset(_ ticket: SpeechAssetInstallGate.Ticket) async {
        guard speechInstall.claim(ticket, language: language, cancelled: Task.isCancelled || !usesSystemSpeech) else { return }
        defer { speechInstall.finish(ticket) }
        guard SpeechTranscriber.isAvailable else { status = .unsupported; return }
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .init(identifier: ticket.language))
        guard ownsSpeechInstall(ticket) else { return }
        guard let locale else { status = .unsupported; return }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        do {
            let request = try await AssetInventory.assetInstallationRequest(supporting: [module])
            guard ownsSpeechInstall(ticket) else { return }
            try await request?.downloadAndInstall()
        } catch {
            guard ownsSpeechInstall(ticket) else { return }
            speechMessage = "语音模型下载未完成，请检查网络和储存空间。"
        }
        guard ownsSpeechInstall(ticket) else { return }
        let observed = await AssetInventory.status(forModules: [module])
        guard ownsSpeechInstall(ticket) else { return }
        status = observed
        if observed == .installed {
            speechMessage = nil
            enabled = true
        }
    }
}
