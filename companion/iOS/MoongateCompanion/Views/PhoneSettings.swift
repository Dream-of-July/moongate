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
    @State private var translationPack = TranslationPackInstallState()
    @State private var translationRefresh: UUID?
    @State private var recoverableTranslation: TranslationRecovery?
    @State private var proposedTranslationRecovery: TranslationRecovery?
    @State private var guide = false

    // Keep pending OS handoffs across Settings presentations.
    private static var translationPackHistory = TranslationPackPreparationHistory()

    private struct TranslationProbe: Equatable {
        let scope: TranslationPackInstallState.Scope
        let refresh: UUID?
    }

    private struct TranslationRecovery {
        let scope: TranslationPackInstallState.Scope
        let pending: UUID
        let checkedAt: ContinuousClock.Instant
    }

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
    private var translationPhase: TranslationPackInstallState.Phase { translationPack.phase(for: language) }
    private var translationProbe: TranslationProbe? {
        translationPack.scope(for: language).map { TranslationProbe(scope: $0, refresh: translationRefresh) }
    }
    private var speechLanguage: Binding<String> {
        Binding(get: { language }, set: { next in
            guard next != language else { return }
            // Invalidate at the selection itself, not when a delayed probe finishes.
            systemSpeech.select(next)
            speechInstall.revoke()
            selectTranslationSource(next)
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
                            Button("下载 \(selectedWhisper.name)") { jobs.downloadAsset(selectedWhisper) }.disabled(jobs.busy)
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
                    if !language.hasPrefix("zh") { translationPackRow }
                } header: { Text("本机字幕") } footer: {
                    if usesSystemSpeech, systemReadiness == .failed {
                        Text("语音模型下载未完成，请检查网络和储存空间。")
                    }
                    if let selectedWhisper, let error = jobs.modelError(for: selectedWhisper) { Text(error) }
                    if let failed = jobs.failedInstall, failed != selectedWhisper,
                       let error = jobs.modelError(for: failed) {
                        Text("上次未切换到 \(failed.name)：\(error)")
                    }
                    if translationPhase == .failed { Text("未能准备翻译包，请检查语言支持和网络。") }
                    if translationPhase == .waiting { Text("翻译包还没就绪，可稍后检查。") }
                }
                .task(id: speechInstall.ticket?.id) { [ticket = speechInstall.ticket] in
                    guard let ticket else { return }
                    await installSpeechAsset(ticket)
                }
                .task(id: translationProbe) { [probe = translationProbe] in
                    guard !Task.isCancelled, let probe, translationProbe == probe else { return }
                    let source = probe.scope.source
                    let checkedAttempt = Self.translationPackHistory.pending(source: source)
                    let availability = await translationAvailability(for: source)
                    guard !Task.isCancelled, translationProbe == probe else { return }
                    if availability.confirmsOutcome, let checkedAttempt {
                        Self.translationPackHistory.resolve(source: source, attempt: checkedAttempt)
                    }
                    let pending = Self.translationPackHistory.pending(source: source)
                    translationPack.recordAvailability(availability, for: probe.scope, pending: pending != nil)
                    if probe.refresh != nil, availability == .supported, let pending, pending == checkedAttempt,
                       translationPhase == .waiting {
                        recoverableTranslation = TranslationRecovery(scope: probe.scope, pending: pending, checkedAt: .now)
                    }
                }
                Section {
                    SubtitleServiceRow()
                    NavigationLink("云端语音识别") { SpeechServiceEditor() }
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
        .onAppear { selectTranslationSource(language) }
        .onChange(of: speechProbe) { previous, next in
            if previous.language != next.language, next.language == language {
                systemSpeech.select(language)
                selectTranslationSource(language)
            }
            if !usesSystemSpeech || speechInstall.ticket?.language != language { speechInstall.revoke() }
        }
        .onChange(of: model.pairing != nil) { _, paired in if paired { close() } }
        .onDisappear {
            speechInstall.revoke()
            translationPack.reset()
            translationRefresh = nil
            recoverableTranslation = nil
            proposedTranslationRecovery = nil
        }
        .confirmationDialog("重新准备翻译包？", isPresented: Binding(
            get: { proposedTranslationRecovery != nil },
            set: { if !$0 { proposedTranslationRecovery = nil } }
        ), presenting: proposedTranslationRecovery) { recovery in
            Button("重新准备") { confirmTranslationRecovery(recovery) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("系统尚未确认翻译包已就绪，也可能仍在下载。继续会再次请求系统准备。")
        }
    }

    private func selectTranslationSource(_ source: String) {
        guard translationPack.scope(for: source) == nil else { return }
        translationRefresh = nil
        recoverableTranslation = nil
        proposedTranslationRecovery = nil
        translationPack.select(source: source)
    }

    private func canRecoverTranslation(_ recovery: TranslationRecovery) -> Bool {
        translationPhase == .waiting && translationPack.scope(for: language) == recovery.scope
            && Self.translationPackHistory.pending(source: language) == recovery.pending
            && TranslationPackInstallState.isRecentRecoveryCheck(recovery.checkedAt)
    }

    private func confirmTranslationRecovery(_ recovery: TranslationRecovery) {
        recoverableTranslation = nil
        guard canRecoverTranslation(recovery) else { return }
        _ = translationPack.beginInstall(source: language, replacing: recovery.pending, checkedAt: recovery.checkedAt)
    }

    @ViewBuilder private var translationPackRow: some View {
        if let ticket = translationPack.request, ticket.scope.source == language {
            HStack { Text("正在准备中文翻译包"); Spacer(); ProgressView() }
                .accessibilityElement(children: .combine)
                .translationTask(.init(
                    source: .init(identifier: ticket.scope.source),
                    target: .init(identifier: TranslationPackInstallState.targetLanguage)
                )) { session in
                    await prepareTranslationPack(ticket, with: session)
                }
                .id(ticket.id)
                .onDisappear { cancelTranslationPack(ticket) }
        } else if translationPhase == .waiting || translationPhase == .unknown {
            Button("检查中文翻译包状态", systemImage: "arrow.clockwise") {
                recoverableTranslation = nil
                translationRefresh = UUID()
            }
            .accessibilityValue(translationStatus)
            if let recovery = recoverableTranslation, canRecoverTranslation(recovery) {
                Button("重新准备…") { proposedTranslationRecovery = recovery }
            }
        } else {
            Button("中文翻译包", systemImage: translationPhase == .installed ? "checkmark.circle" : "arrow.down.circle") {
                guard Self.translationPackHistory.pending(source: language) == nil else { return }
                _ = translationPack.beginInstall(source: language)
            }
            .disabled(!translationPhase.canInstall || Self.translationPackHistory.pending(source: language) != nil)
            .accessibilityValue(translationStatus)
        }
    }

    private var translationStatus: String {
        switch translationPhase {
        case .checking: "正在检查"
        case .installed: "已下载"
        case .unsupported: "不支持"
        case .waiting: "尚未就绪"
        case .unknown: "无法确认状态"
        case .failed: "未能准备，可重试"
        case .downloadable, .preparing: "未下载"
        }
    }

    private func translationAvailability(for source: String) async -> TranslationPackInstallState.Availability {
        let availability = await LanguageAvailability().status(from: .init(identifier: source),
            to: .init(identifier: TranslationPackInstallState.targetLanguage))
        switch availability {
        case .supported: return .supported
        case .installed: return .installed
        case .unsupported: return .unsupported
        @unknown default: return .unknown
        }
    }

    private func ownsTranslationPack(_ ticket: TranslationPackInstallState.Ticket) -> Bool {
        !Task.isCancelled && language == ticket.scope.source && translationPack.owns(ticket)
    }

    private func cancelTranslationPack(_ ticket: TranslationPackInstallState.Ticket) {
        translationPack.cancel(ticket, pending: Self.translationPackHistory.pending(source: ticket.scope.source) != nil)
    }

    private func prepareTranslationPack(_ ticket: TranslationPackInstallState.Ticket, with session: TranslationSession) async {
        guard !Task.isCancelled, language == ticket.scope.source, translationPack.claim(ticket) else { return }
        defer { cancelTranslationPack(ticket) }
        let source = ticket.scope.source
        let prior = ticket.replaces
        if prior != nil, !Self.translationPackHistory.allowsRecoveryCheck(ticket) { return }
        let readiness = await translationAvailability(for: source)
        guard ownsTranslationPack(ticket) else { return }
        if let prior {
            switch Self.translationPackHistory.recoveryDecision(ticket, readiness: readiness) {
            case .wait:
                return
            case let .settle(outcome):
                Self.translationPackHistory.resolve(source: ticket.scope.source, attempt: prior)
                translationPack.finishInstall(ticket, with: .availability(outcome))
                return
            case .prepare:
                break
            }
        } else {
            guard Self.translationPackHistory.pending(source: source) == nil else { return }
            switch readiness {
            case .installed, .unsupported:
                translationPack.finishInstall(ticket, with: .availability(readiness))
                return
            case .unknown:
                translationPack.finishInstall(ticket, with: .unverifiedBeforeHandoff)
                return
            case .supported:
                break
            }
        }
        guard Self.translationPackHistory.start(ticket) else { return }
        do {
            try await session.prepareTranslation()
            // Apple's preparation can also return while a download is in progress.
            // Check only this pair, without reusing the view-bound session after suspension.
            for attempt in 0..<6 {
                guard ownsTranslationPack(ticket) else { return }
                let availability = await translationAvailability(for: ticket.scope.source)
                guard ownsTranslationPack(ticket) else { return }
                if availability.confirmsOutcome || attempt == 5 {
                    if availability.confirmsOutcome {
                        Self.translationPackHistory.resolve(source: ticket.scope.source, attempt: ticket.id)
                    }
                    translationPack.finishInstall(ticket, with: .availability(availability))
                    return
                }
                try await Task.sleep(for: .seconds(2))
            }
        } catch {
            // An error after handoff is inconclusive. One current-pair read may
            // settle actual readiness, without invoking this session again.
            guard ownsTranslationPack(ticket) else { return }
            let observed = await translationAvailability(for: source)
            guard ownsTranslationPack(ticket), observed.confirmsOutcome else { return }
            Self.translationPackHistory.resolve(source: source, attempt: ticket.id)
            translationPack.finishInstall(ticket, with: .availability(observed))
        }
    }

    private func close() {
        speechInstall.revoke()
        translationPack.reset()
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
