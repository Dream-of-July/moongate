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

/// Read-only Apple capability shared by Settings and its pushed picker.
/// A result is only about the language it was probed for.
@MainActor @Observable
final class SystemSpeechAvailability {
    private var probe = SpeechSystemProbe()

    func taskKey(language: String, installing: Bool) -> SpeechSystemProbe.TaskKey {
        probe.taskKey(language: language, installing: installing)
    }
    func select(_ language: String) { probe.select(language) }
    func begin(_ language: String) -> SpeechSystemProbe.Ticket { probe.begin(language) }
    func owns(_ ticket: SpeechSystemProbe.Ticket) -> Bool { probe.owns(ticket) }
    func willInstall(for language: String) { probe.willInstall(for: language) }

    func record(_ status: AssetInventory.Status, from ticket: SpeechSystemProbe.Ticket) {
        probe.record(Self.project(status), from: ticket)
    }

    func recordInstallation(_ status: AssetInventory.Status, failed: Bool, for language: String) {
        probe.recordInstallation(Self.project(status), failed: failed, for: language)
    }

    func readiness(for language: String, installing: Bool = false) -> SpeechRecognizerStatus {
        probe.readiness(for: language, installing: installing)
    }

    private static func project(_ observed: AssetInventory.Status) -> SpeechRecognizerStatus {
        switch observed {
        case .installed: .ready
        case .supported: .needsDownload
        case .downloading: .downloading
        case .unsupported: .unavailable
        @unknown default: .unknown
        }
    }
}

struct PhoneSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage("speechLocale") private var language = "en-US"
    @AppStorage("localSpeech") private var enabled = false
    @AppStorage(SpeechJobs.preference) private var engine = ""
    @State private var systemSpeech = SystemSpeechAvailability()
    @State private var speechInstall = SpeechAssetInstallGate()
    @State private var message: String?
    @State private var install: TranslationSession.Configuration?
    @State private var guide = false
    @State private var translated = false

    private struct SpeechProbe: Equatable {
        let language: String
        let engine: String
    }

    private var installing: Bool { speechInstall.ticket != nil }
    private var usesSystemSpeech: Bool { SpeechModel(rawValue: engine) == nil }
    private var speechProbe: SpeechProbe { .init(language: language, engine: engine) }
    private var speechProbeTask: SpeechSystemProbe.TaskKey {
        systemSpeech.taskKey(language: language, installing: installing)
    }
    private var jobs: SpeechJobs { .shared }
    private var selectedWhisper: SpeechModel? { SpeechModel(rawValue: engine) }
    private var systemReadiness: SpeechRecognizerStatus {
        systemSpeech.readiness(for: language, installing: speechInstall.ticket?.language == language)
    }
    private var speechLanguage: Binding<String> {
        Binding(get: { language }, set: { next in
            guard next != language else { return }
            // Invalidate at the selection itself, not when a delayed probe finishes.
            systemSpeech.select(next)
            speechInstall.revoke()
            language = next
        })
    }
    private var speechModelName: String {
        if let selectedWhisper { return "\(selectedWhisper.name) · \(jobs.readiness(of: selectedWhisper, language: language).text)" }
        return systemReadiness == .unavailable ? systemReadiness.systemTitle : "\(systemReadiness.systemTitle) · \(systemReadiness.text)"
    }
    private var recognizerAlternative: String? { usesSystemSpeech ? systemReadiness.systemAlternative : nil }

    var body: some View {
        let scheduledProbe = speechProbeTask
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
                    SpeechLanguagePicker(language: speechLanguage)
                        .disabled(installing || engine == SpeechModel.english.rawValue)
                    NavigationLink { SpeechModelPicker(systemSpeech: systemSpeech) } label: {
                        LabeledContent {
                            Text(speechModelName).multilineTextAlignment(.trailing)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("识别模型")
                                if let recognizerAlternative {
                                    Text(recognizerAlternative).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .accessibilityLabel("识别模型")
                    .accessibilityValue([speechModelName, recognizerAlternative].compactMap { $0 }.joined(separator: "，"))
                    .accessibilityHint("打开模型选择")
                    .disabled(installing)
                    if let downloading = jobs.downloading {
                        HStack {
                            Text("正在下载 \(downloading.name)")
                            Spacer()
                            ProgressView()
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityValue((jobs.fraction ?? 0).formatted(.percent))
                    }
                    if let selectedWhisper {
                        switch jobs.readiness(of: selectedWhisper, language: language) {
                        case .ready:
                            Toggle("直链无字幕时自动识别", isOn: $enabled).tint(.green)
                        case .needsDownload, .failed:
                            Button("下载 \(selectedWhisper.name)") { jobs.install(selectedWhisper) }.disabled(jobs.busy)
                        default:
                            EmptyView()
                        }
                    } else {
                        switch systemReadiness {
                        case .checking, .downloading:
                            HStack {
                                Text(systemReadiness == .checking ? "正在检查语音模型" : "正在下载语音模型")
                                Spacer()
                                ProgressView()
                            }
                        case .ready:
                            Toggle("直链无字幕时自动识别", isOn: $enabled).tint(.green)
                        case .needsDownload, .failed:
                            Button("下载语音模型", systemImage: "arrow.down.circle") {
                                if speechInstall.begin(language: language) != nil { systemSpeech.willInstall(for: language) }
                            }
                        default:
                            EmptyView()
                        }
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
                    if usesSystemSpeech, systemReadiness == .failed {
                        Text("语音模型下载未完成，请检查网络和储存空间。")
                    }
                    if let selectedWhisper, let error = jobs.modelError(for: selectedWhisper) { Text(error) }
                    if let failed = jobs.failedInstall, failed != selectedWhisper,
                       let error = jobs.modelError(for: failed) {
                        Text("上次未切换到 \(failed.name)：\(error)")
                    }
                    if let message { Text(message) }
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
        // Keep the probe mounted while Settings pushes its recognizer picker.
        // Looking up availability never installs an asset or touches the choice.
        .task(id: scheduledProbe) {
            guard !Task.isCancelled, !scheduledProbe.installing, speechProbeTask == scheduledProbe else { return }
            let ticket = systemSpeech.begin(scheduledProbe.language)
            repeat {
                await checkSpeechStatus(ticket)
                if !currentSpeechProbe(ticket) || systemSpeech.readiness(for: ticket.language) != .downloading { return }
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        }
        .onChange(of: speechProbe) { previous, next in
            if previous.language != next.language, next.language == language { systemSpeech.select(language) }
            if !usesSystemSpeech || speechInstall.ticket?.language != language { speechInstall.revoke() }
        }
        .onChange(of: model.pairing != nil) { _, paired in if paired { close() } }
        .onDisappear { speechInstall.revoke() }
    }

    private func close() {
        speechInstall.revoke()
        dismiss()
    }

    private func currentSpeechProbe(_ ticket: SpeechSystemProbe.Ticket) -> Bool {
        !Task.isCancelled && !installing && language == ticket.language && systemSpeech.owns(ticket)
    }

    private func checkSpeechStatus(_ ticket: SpeechSystemProbe.Ticket) async {
        guard currentSpeechProbe(ticket) else { return }
        guard SpeechTranscriber.isAvailable else { systemSpeech.record(.unsupported, from: ticket); return }
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .init(identifier: ticket.language))
        guard currentSpeechProbe(ticket) else { return }
        guard let locale else { systemSpeech.record(.unsupported, from: ticket); return }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let observed = await AssetInventory.status(forModules: [module])
        guard currentSpeechProbe(ticket) else { return }
        systemSpeech.record(observed, from: ticket)
    }

    private func ownsSpeechInstall(_ ticket: SpeechAssetInstallGate.Ticket) -> Bool {
        usesSystemSpeech && speechInstall.owns(ticket, language: language, cancelled: Task.isCancelled)
    }

    private func installSpeechAsset(_ ticket: SpeechAssetInstallGate.Ticket) async {
        guard speechInstall.claim(ticket, language: language, cancelled: Task.isCancelled || !usesSystemSpeech) else { return }
        defer { speechInstall.finish(ticket) }
        guard SpeechTranscriber.isAvailable else { systemSpeech.recordInstallation(.unsupported, failed: false, for: ticket.language); return }
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .init(identifier: ticket.language))
        guard ownsSpeechInstall(ticket) else { return }
        guard let locale else { systemSpeech.recordInstallation(.unsupported, failed: false, for: ticket.language); return }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        var failed = false
        do {
            let request = try await AssetInventory.assetInstallationRequest(supporting: [module])
            guard ownsSpeechInstall(ticket) else { return }
            try await request?.downloadAndInstall()
        } catch {
            guard ownsSpeechInstall(ticket) else { return }
            failed = true
        }
        guard ownsSpeechInstall(ticket) else { return }
        let observed = await AssetInventory.status(forModules: [module])
        guard ownsSpeechInstall(ticket) else { return }
        systemSpeech.recordInstallation(observed, failed: failed, for: ticket.language)
        if observed == .installed { enabled = true }
    }
}
