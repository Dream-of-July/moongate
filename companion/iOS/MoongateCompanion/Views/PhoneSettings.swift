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
    @State private var speechInstall = SpeechAssetInstallGate()
    @State private var speechMessage: String?
    @State private var translationPack = TranslationPackInstallState()
    @State private var translationRefresh: UUID?
    @State private var recoverableTranslation: TranslationRecovery?
    @State private var proposedTranslationRecovery: TranslationRecovery?
    @State private var guide = false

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

    private struct SpeechProbeTask: Equatable {
        let selection: SpeechProbe
        let installing: Bool
    }

    private var installing: Bool { speechInstall.ticket != nil }
    private var usesSystemSpeech: Bool { SpeechModel(rawValue: engine) == nil }
    private var speechProbe: SpeechProbe { .init(language: language, engine: engine) }
    private var translationPhase: TranslationPackInstallState.Phase { translationPack.phase(for: language) }
    private var translationProbe: TranslationProbe? {
        translationPack.scope(for: language).map { TranslationProbe(scope: $0, refresh: translationRefresh) }
    }
    private var languageSelection: Binding<String> {
        Binding(get: { language }, set: { next in
            selectTranslationSource(next)
            language = next
        })
    }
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
                    SpeechLanguagePicker(language: languageSelection)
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
                            if speechInstall.begin(language: language) != nil { speechMessage = nil }
                        }
                    } else {
                        Text("系统识别不可用，可选 Whisper").foregroundStyle(.secondary)
                    }
                    if !language.hasPrefix("zh") { translationPackRow }
                } header: { Text("本机字幕") } footer: {
                    if let speechMessage { Text(speechMessage) }
                    if let selected = SpeechModel(rawValue: engine),
                       let error = SpeechJobs.shared.modelError(for: selected) { Text(error) }
                    if translationPhase == .failed { Text("未能准备翻译包，请检查语言支持和网络。") }
                    if translationPhase == .waiting { Text("翻译包还没就绪，可稍后检查。") }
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
                .task(id: translationProbe) { [probe = translationProbe] in
                    guard !Task.isCancelled, let probe, translationProbe == probe else { return }
                    let source = probe.scope.source
                    let checkedAttempt = model.translationPackHistory.pending(source: source)
                    let availability = await translationAvailability(for: source)
                    guard !Task.isCancelled, translationProbe == probe else { return }
                    if availability.confirmsOutcome, let checkedAttempt {
                        model.translationPackHistory.resolve(source: source, attempt: checkedAttempt)
                    }
                    let pending = model.translationPackHistory.pending(source: source)
                    translationPack.recordAvailability(availability, for: probe.scope, pending: pending != nil)
                    if probe.refresh != nil, availability == .supported, let pending, pending == checkedAttempt,
                       translationPhase == .waiting {
                        recoverableTranslation = TranslationRecovery(scope: probe.scope, pending: pending, checkedAt: .now)
                    }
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
        .onAppear { selectTranslationSource(language) }
        .onChange(of: language) { _, choice in selectTranslationSource(choice) }
        .onChange(of: speechProbe) { _, next in
            if !usesSystemSpeech || speechInstall.ticket?.language != next.language { speechInstall.revoke() }
            speechMessage = nil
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
            && model.translationPackHistory.pending(source: language) == recovery.pending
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
                guard model.translationPackHistory.pending(source: language) == nil else { return }
                _ = translationPack.beginInstall(source: language)
            }
            .disabled(!translationPhase.canInstall || model.translationPackHistory.pending(source: language) != nil)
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
        translationPack.cancel(ticket, pending: model.translationPackHistory.pending(source: ticket.scope.source) != nil)
    }

    private func prepareTranslationPack(_ ticket: TranslationPackInstallState.Ticket, with session: TranslationSession) async {
        guard !Task.isCancelled, language == ticket.scope.source, translationPack.claim(ticket) else { return }
        defer { cancelTranslationPack(ticket) }
        let source = ticket.scope.source
        let prior = ticket.replaces
        if prior != nil, !model.translationPackHistory.allowsRecoveryCheck(ticket) { return }
        let readiness = await translationAvailability(for: source)
        guard ownsTranslationPack(ticket) else { return }
        if let prior {
            switch model.translationPackHistory.recoveryDecision(ticket, readiness: readiness) {
            case .wait:
                return
            case let .settle(outcome):
                model.translationPackHistory.resolve(source: ticket.scope.source, attempt: prior)
                translationPack.finishInstall(ticket, with: .availability(outcome))
                return
            case .prepare:
                break
            }
        } else {
            guard model.translationPackHistory.pending(source: source) == nil else { return }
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
        guard model.translationPackHistory.start(ticket) else { return }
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
                        model.translationPackHistory.resolve(source: ticket.scope.source, attempt: ticket.id)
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
            model.translationPackHistory.resolve(source: source, attempt: ticket.id)
            translationPack.finishInstall(ticket, with: .availability(observed))
        }
    }

    private func close() {
        speechInstall.revoke()
        translationPack.reset()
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
