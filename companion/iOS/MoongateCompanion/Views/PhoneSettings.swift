import MoongateStream
import Speech
import PhoneWhisper
import SwiftUI
import Translation

struct SpeechLanguagePicker: View {
    @Binding var language: String
    private let languages = ["en-US", "ja-JP", "ko-KR", "zh-CN", "fr-FR", "de-DE", "es-ES", "it-IT", "pt-BR"]

    var body: some View {
        Picker("视频语言", selection: $language) {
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
    @State private var installing = false
    @State private var message: String?
    @State private var install: TranslationSession.Configuration?
    @State private var guide = false
    @State private var translated = false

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
                        LabeledContent("识别模型", value: SpeechModel(rawValue: engine)?.name ?? "系统识别")
                    }
                    .disabled(installing)
                    if let model = SpeechModel(rawValue: engine) {
                        if SpeechJobs.shared.installed.contains(model) {
                            Toggle("直链无字幕时自动识别", isOn: $enabled)
                                .tint(.green)
                        } else {
                            Button("下载 \(model.name)") { SpeechJobs.shared.install(model) }
                                .disabled(SpeechJobs.shared.busy)
                        }
                    } else if installing || status == nil || status == .downloading {
                        HStack { Text(status == nil ? "正在检查语音模型" : "正在下载语音模型"); Spacer(); ProgressView() }
                    } else if status == .installed {
                        Toggle("直链无字幕时自动识别", isOn: $enabled)
                            .tint(.green)
                    } else if status == .supported {
                        Button("下载语音模型", systemImage: "arrow.down.circle") {
                            Task { await check(download: true) }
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
                    if let message { Text(message) }
                }
                .task(id: language) {
                    repeat {
                        await check(download: false)
                        if status != .downloading { return }
                        try? await Task.sleep(for: .seconds(2))
                    } while !Task.isCancelled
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
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(role: .close) { dismiss() } } }
        }
        .tint(.primary)
        .onChange(of: model.pairing != nil) { _, paired in if paired { dismiss() } }
    }

    private func check(download: Bool) async {
        let id = language
        message = nil
        if download { installing = true } else { status = nil }
        defer { if download { installing = false } }
        guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: id)) else {
            if id == language { status = .unsupported }
            return
        }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if download {
            do {
                let request = try await AssetInventory.assetInstallationRequest(supporting: [module])
                try await request?.downloadAndInstall()
            } catch { message = "语音模型下载未完成，请检查网络和储存空间。" }
        }
        let current = await AssetInventory.status(forModules: [module])
        guard id == language, !Task.isCancelled else { return }
        status = current
        if download && current == .installed { enabled = true }
    }
}
