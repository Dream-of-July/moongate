import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 设置里的「翻译服务」只有这几种选择。更细的引擎区分由 App 自己决定，不让人去选。
enum SettingsTranslationProvider: String, CaseIterable, Identifiable {
    /// 这台 Mac 自带的系统翻译，不需要账号。
    case apple
    /// 使用 Anthropic 接口的 API 服务。
    case anthropic
    /// 使用 OpenAI 接口的 API 服务。
    case openAI

    var id: String { rawValue }

    var localizationKey: String {
        switch self {
        case .apple: return L.Settings.translationProviderApple
        case .anthropic: return L.Settings.translationProviderAnthropic
        case .openAI: return L.Settings.translationProviderOpenAI
        }
    }

    /// API 服务对应的引擎；系统翻译没有。
    var apiEngine: TranslationEngine? {
        switch self {
        case .apple: return nil
        case .anthropic: return .anthropicCompatible
        case .openAI: return .openAICompatible
        }
    }

    init?(apiEngine: TranslationEngine) {
        switch apiEngine {
        case .anthropicCompatible:
            self = .anthropic
        case .openAICompatible:
            self = .openAI
        case .appleTranslationLowLatency,
             .appleTranslationHighFidelity,
             .appleFoundationOnDevice,
             .appleFoundationPCC,
             .appleFoundationCloudPro:
            return nil
        }
    }
}

/// 已保存的三组服务字段。界面平时只显示一组，其余两组默认跟随它。
enum SettingsServiceSlot: Equatable {
    case main
    case translation
    case summary
}

// MARK: - 翻译

extension SettingsView {
    @ViewBuilder
    var translationPane: some View {
        translationServiceSection
        Section {
            Toggle(localizer.t(L.Settings.showAdvancedTranslation), isOn: $translationAdvancedExpanded)
        }
        if translationAdvancedExpanded {
            translationBehaviorSection
            if showsSeparateTranslationSection {
                separateTranslationServiceSection
            }
            summaryServiceSection
        }
    }

    // MARK: 一个翻译服务

    private var translationServiceSection: some View {
        Section {
            targetLanguagePicker
            Picker(localizer.t(L.Settings.translationService), selection: translationProviderBinding) {
                ForEach(offeredTranslationProviders) { provider in
                    Text(localizer.t(provider.localizationKey)).tag(provider)
                }
            }
            if selectedTranslationProvider == .apple {
                appleTranslationStatusRow
            } else {
                primaryServiceEditor
            }
        } header: {
            Text(localizer.t(L.Settings.translationSection))
        } footer: {
            Text(localizer.t(selectedTranslationProvider == .apple
                ? L.Settings.translationAppleFooter
                : L.Settings.translationServiceFooter))
        }
    }

    /// 系统翻译需要较新的系统；这台 Mac 用不了时不把它列出来（已经选了它的除外）。
    static var systemTranslationIsAvailable: Bool {
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }

    /// 选「系统翻译」时写入的引擎，与欢迎页一致。已保存的其他系统引擎不会被改写。
    static let preferredSystemTranslationEngine: TranslationEngine = .appleTranslationLowLatency

    var offeredTranslationProviders: [SettingsTranslationProvider] {
        var providers: [SettingsTranslationProvider] = []
        if Self.systemTranslationIsAvailable || selectedTranslationProvider == .apple {
            providers.append(.apple)
        }
        providers.append(.anthropic)
        providers.append(.openAI)
        return providers
    }

    /// 界面上平时编辑哪一组字段：通常是主服务；只有主服务不是 API 服务、
    /// 而字幕翻译单独配了 API 服务时，才直接编辑那一组。
    var primaryServiceSlot: SettingsServiceSlot {
        if !draft.translationFollowsDefault,
           draft.translationEngine.requiresCloudConfiguration,
           !draft.aiEngine.requiresCloudConfiguration {
            return .translation
        }
        return .main
    }

    /// 主服务之外，字幕翻译另有一组自己的 API 服务。
    var hasSeparateTranslationService: Bool {
        !draft.translationFollowsDefault
            && draft.translationEngine.requiresCloudConfiguration
            && draft.aiEngine.requiresCloudConfiguration
    }

    var selectedTranslationProvider: SettingsTranslationProvider {
        let effectiveEngine: TranslationEngine = draft.effectiveTranslationConfig.engine
        guard effectiveEngine.requiresCloudConfiguration else { return .apple }
        let primaryEngine: TranslationEngine = primaryServiceSlot == .translation
            ? draft.translationEngine
            : draft.aiEngine
        return SettingsTranslationProvider(apiEngine: primaryEngine)
            ?? SettingsTranslationProvider(apiEngine: effectiveEngine)
            ?? .anthropic
    }

    private var translationProviderBinding: Binding<SettingsTranslationProvider> {
        Binding(
            get: { selectedTranslationProvider },
            set: { selectTranslationProvider($0) }
        )
    }

    func selectTranslationProvider(_ provider: SettingsTranslationProvider) {
        guard provider != selectedTranslationProvider else { return }
        if let engine = provider.apiEngine {
            if primaryServiceSlot == .translation {
                setEngine(engine, for: .translation)
            } else if !draft.translationEngine.requiresCloudConfiguration,
                      !draft.aiEngine.requiresCloudConfiguration,
                      hasSavedTranslationSlotService {
                // 从系统翻译切回 API 服务，而主服务不是 API 服务：字幕翻译之前单独配过的那组
                // 地址和密钥还在，接着用它，不切到空的主服务。
                // 先恢复这组字段原来的接口，换成别的接口时由 setEngine 按规则处理模型名。
                draft.translationEngine = TranslationEngine.compatible(with: draft.translationProvider)
                setEngine(engine, for: .translation)
                draft.translationFollowsDefault = false
            } else {
                setEngine(engine, for: .main)
                if !draft.translationEngine.requiresCloudConfiguration {
                    // 之前选的是系统翻译：改回跟随主服务。
                    draft.translationFollowsDefault = true
                }
            }
        } else {
            // 系统翻译只接管字幕翻译。已保存的 API 服务原样保留，总结等功能继续用它。
            draft.translationEngine = Self.preferredSystemTranslationEngine
            draft.translationFollowsDefault = false
        }
        refreshDraftRuntimeReadiness()
    }

    /// 字幕翻译自己那组字段里存着一个填好的 API 服务（地址和密钥都有）。
    var hasSavedTranslationSlotService: Bool {
        !draft.translationBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.translationAuthToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 换接口类型：不同接口的模型名不通用，清掉旧模型；地址是空的或仍是官方默认值时换成新接口的默认地址。
    func setEngine(_ engine: TranslationEngine, for slot: SettingsServiceSlot) {
        let defaults: Set<String> = Set(TranslationProvider.allCases.map(\.defaultBaseURL))
        switch slot {
        case .main:
            let previous: TranslationEngine = draft.aiEngine
            guard previous != engine else { return }
            draft.aiEngine = engine
            if let oldProvider = previous.legacyProvider, oldProvider != engine.legacyProvider {
                draft.aiModel = ""
            }
            let trimmed: String = draft.aiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if let provider = engine.legacyProvider, trimmed.isEmpty || defaults.contains(trimmed) {
                draft.aiBaseURL = provider.defaultBaseURL
            }
        case .translation:
            let previous: TranslationEngine = draft.translationEngine
            guard previous != engine else { return }
            draft.translationEngine = engine
            if let oldProvider = previous.legacyProvider, oldProvider != engine.legacyProvider {
                draft.translationModel = ""
            }
            let trimmed: String = draft.translationBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if let provider = engine.legacyProvider {
                draft.translationProvider = provider
                if trimmed.isEmpty || defaults.contains(trimmed) {
                    draft.translationBaseURL = provider.defaultBaseURL
                }
            }
        case .summary:
            let previous: TranslationEngine = draft.summaryEngine
            guard previous != engine else { return }
            draft.summaryEngine = engine
            if let oldProvider = previous.legacyProvider, oldProvider != engine.legacyProvider {
                draft.summaryModel = ""
            }
            let trimmed: String = draft.summaryBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if let provider = engine.legacyProvider, trimmed.isEmpty || defaults.contains(trimmed) {
                draft.summaryBaseURL = provider.defaultBaseURL
            }
        }
    }

    // MARK: API 服务的地址、密钥与模型

    @ViewBuilder
    private var primaryServiceEditor: some View {
        if primaryServiceSlot == .translation {
            translationSlotEditor
        } else {
            mainSlotEditor
        }
    }

    private var mainSlotEditor: some View {
        SettingsServiceEditor(
            baseURL: $draft.aiBaseURL,
            modelName: $draft.aiModel,
            authToken: $draft.aiAuthToken,
            savedAuthToken: model.settings.aiAuthToken,
            baseURLPrompt: baseURLPrompt(for: draft.aiEngine),
            resetToken: "main." + draft.aiEngine.rawValue,
            // 检查连接只针对正在编辑的这一组，不会用到另外两组的地址或密钥。
            settingsForRequest: { requestSettings(for: .main) },
            commitDraft: commitDraftImmediately
        )
    }

    private var translationSlotEditor: some View {
        SettingsServiceEditor(
            baseURL: $draft.translationBaseURL,
            modelName: $draft.translationModel,
            authToken: $draft.translationAuthToken,
            savedAuthToken: model.settings.translationAuthToken,
            baseURLPrompt: baseURLPrompt(for: draft.translationEngine),
            resetToken: "translation." + draft.translationEngine.rawValue,
            settingsForRequest: { requestSettings(for: .translation) },
            commitDraft: commitDraftImmediately
        )
    }

    private var summarySlotEditor: some View {
        SettingsServiceEditor(
            baseURL: $draft.summaryBaseURL,
            modelName: $draft.summaryModel,
            authToken: $draft.summaryAuthToken,
            savedAuthToken: model.settings.summaryAuthToken,
            baseURLPrompt: baseURLPrompt(for: draft.summaryEngine),
            resetToken: "summary." + draft.summaryEngine.rawValue,
            settingsForRequest: { requestSettings(for: .summary) },
            commitDraft: commitDraftImmediately
        )
    }

    /// 把某一组字段固化进一份可直接调用的设置，供检查连接使用。
    func requestSettings(for slot: SettingsServiceSlot) -> AppSettings {
        let config: LLMEndpointConfig
        switch slot {
        case .main:
            config = LLMEndpointConfig(
                engine: draft.aiEngine,
                baseURL: draft.aiBaseURL,
                model: draft.aiModel,
                authToken: draft.aiAuthToken
            )
        case .translation:
            config = LLMEndpointConfig(
                engine: draft.translationEngine,
                baseURL: draft.translationBaseURL,
                model: draft.translationModel,
                authToken: draft.translationAuthToken
            )
        case .summary:
            config = LLMEndpointConfig(
                engine: draft.summaryEngine,
                baseURL: draft.summaryBaseURL,
                model: draft.summaryModel,
                authToken: draft.summaryAuthToken
            )
        }
        return draft.applyingTranslationConfig(config)
    }

    private func baseURLPrompt(for engine: TranslationEngine) -> String {
        switch engine.legacyProvider ?? .anthropic {
        case .anthropic: return TranslationProvider.anthropic.defaultBaseURL
        case .openai: return TranslationProvider.openai.defaultBaseURL
        }
    }

    // MARK: 系统翻译：一行状态，一个动作

    private var appleTranslationStatusRow: some View {
        let readiness: TranslationReadiness = draftRuntimeReadiness
            ?? draft.translationReadiness(context: translationReadinessContext())
        return LabeledContent {
            appleTranslationAction(for: readiness)
        } label: {
            SettingsStatusLabel(
                text: readiness.isReady
                    ? localizer.t(L.Settings.translationSystemReady)
                    : readinessMessage(readiness),
                tone: readiness.isReady ? .positive : .warning
            )
        }
    }

    @ViewBuilder
    private func appleTranslationAction(for readiness: TranslationReadiness) -> some View {
        if !readiness.isReady {
            switch primaryReadinessIssueKind(readiness) {
            case .some(.needsLanguageDownload):
                Button(localizer.t(L.Settings.appleActionOpenLanguageSettings)) {
                    openSystemSettings(pane: "com.apple.Localization-Settings.extension")
                }
                .help(localizer.t(L.Settings.appleActionOpenLanguageSettingsHelp))
            case .some(.appleIntelligenceUnavailable), .some(.modelUnavailable):
                Button(localizer.t(L.Settings.appleActionOpenAppleIntelligenceSettings)) {
                    openSystemSettings(pane: "com.apple.Siri-Settings.extension")
                }
                .help(localizer.t(L.Settings.appleActionOpenAppleIntelligenceSettingsHelp))
            case .some(.needsRuntimeVerification),
                 .some(.unsupportedLanguagePair),
                 .some(.needsExecutionAdapter),
                 .some(.pccUnavailable),
                 .some(.needsConfiguration),
                 .none:
                Button(localizer.t(L.Settings.appleActionRefresh)) {
                    refreshDraftRuntimeReadiness()
                }
                .help(localizer.t(L.Settings.appleActionRefreshHelp))
            }
        }
    }

    /// 检查系统翻译要给出一对语言：默认原声语言没指定时，用一门常见的外语代替。
    func translationReadinessContext() -> TranslationContext {
        let preferred: String = draft.preferredSourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: String
        if !preferred.isEmpty, preferred != "auto" {
            source = preferred
        } else if draft.translationTargetLanguage.hasPrefix("en") {
            source = "ja"
        } else {
            source = "en"
        }
        return draft.makeTranslationContext(sourceLanguage: source)
    }

    func refreshDraftRuntimeReadiness() {
        draftRuntimeReadinessTask?.cancel()
        let settings: AppSettings = draft
        let context: TranslationContext = translationReadinessContext()
        draftRuntimeReadiness = settings.translationReadiness(context: context)
        draftRuntimeReadinessTask = Task {
            let readiness = await settings.translationRuntimeReadiness(
                context: context,
                evaluator: AppleRuntimeReadinessEvaluator()
            )
            guard !Task.isCancelled else { return }
            draftRuntimeReadiness = readiness
        }
    }

    private func primaryReadinessIssueKind(_ readiness: TranslationReadiness) -> TranslationReadinessIssue.Kind? {
        readiness.issues
            .min { readinessIssuePriority($0.kind) < readinessIssuePriority($1.kind) }?
            .kind
    }

    private func readinessMessage(_ readiness: TranslationReadiness) -> String {
        if readiness.isReady { return localizer.t(L.Settings.translationSystemReady) }
        return readiness.issues
            .min { readinessIssuePriority($0.kind) < readinessIssuePriority($1.kind) }?
            .message
            ?? localizer.t(L.Settings.readinessUnavailable)
    }

    private func readinessIssuePriority(_ kind: TranslationReadinessIssue.Kind) -> Int {
        switch kind {
        case .needsConfiguration:
            return 0
        case .pccUnavailable:
            return 1
        case .appleIntelligenceUnavailable:
            return 2
        case .unsupportedLanguagePair:
            return 3
        case .needsRuntimeVerification:
            return 4
        case .needsLanguageDownload:
            return 5
        case .modelUnavailable:
            return 6
        case .needsExecutionAdapter:
            return 7
        }
    }

    /// 打开「系统设置」里对应的那一页；打不开时退回到系统设置首页。
    private func openSystemSettings(pane: String) {
        #if canImport(AppKit)
        if let url = URL(string: "x-apple.systempreferences:" + pane), NSWorkspace.shared.open(url) {
            return
        }
        if let fallback = URL(string: "x-apple.systempreferences:") {
            NSWorkspace.shared.open(fallback)
        }
        #endif
    }

    // MARK: 高级：原声语言与翻译方式

    private var translationBehaviorSection: some View {
        Section {
            Picker(localizer.t(L.Settings.defaultSourceLanguage), selection: $draft.preferredSourceLanguage) {
                ForEach(ViewModel.sourceLanguagePreferenceOptions) { option in
                    Text(preferredSourceLanguageLabel(option.code)).tag(option.code)
                }
            }
            Toggle(localizer.t(L.Settings.smartTranslationPrompts), isOn: $draft.smartTranslationPromptsEnabled)
                .disabled(!summaryCanGenerateText && !draft.smartTranslationPromptsEnabled)
        } footer: {
            Text(localizer.t(summaryCanGenerateText
                ? L.Settings.translationBehaviorFooter
                : L.Settings.translationPlanningNeedsService))
        }
    }

    /// 翻译规划和内容总结都要能生成文本的服务；系统翻译做不到。
    private var summaryCanGenerateText: Bool {
        draft.effectiveSummaryConfig.engine.canGenerateText
    }

    private func preferredSourceLanguageLabel(_ code: String) -> String {
        if code == "auto" {
            return localizer.t(L.Ready.sourceLanguageAuto)
        }
        return TranslationLanguage.sourceDisplayName(for: code) ?? code
    }

    // MARK: 高级：字幕翻译单独使用的服务

    /// 主服务就是 API 服务时，才谈得上「另外再配一组」。
    private var showsSeparateTranslationSection: Bool {
        selectedTranslationProvider != .apple && primaryServiceSlot == .main
    }

    private var separateTranslationServiceSection: some View {
        Section {
            Toggle(localizer.t(L.Settings.separateTranslationService), isOn: separateTranslationBinding)
            if hasSeparateTranslationService {
                Picker(localizer.t(L.Settings.serviceInterface), selection: translationSlotEngineBinding) {
                    Text(localizer.t(L.Settings.translationProviderAnthropic)).tag(TranslationEngine.anthropicCompatible)
                    Text(localizer.t(L.Settings.translationProviderOpenAI)).tag(TranslationEngine.openAICompatible)
                }
                translationSlotEditor
            }
        } footer: {
            Text(localizer.t(L.Settings.separateTranslationFooter))
        }
    }

    private var separateTranslationBinding: Binding<Bool> {
        Binding(
            get: { hasSeparateTranslationService },
            set: { isOn in
                if isOn {
                    if !draft.translationEngine.requiresCloudConfiguration {
                        draft.translationEngine = TranslationEngine.compatible(with: draft.translationProvider)
                    }
                    draft.translationFollowsDefault = false
                } else {
                    // 关掉只是改回跟随主服务；这一组已填的地址、模型和密钥仍然保存着。
                    draft.translationFollowsDefault = true
                }
                refreshDraftRuntimeReadiness()
            }
        )
    }

    private var translationSlotEngineBinding: Binding<TranslationEngine> {
        Binding(
            get: { draft.translationEngine },
            set: { setEngine($0, for: .translation) }
        )
    }

    // MARK: 高级：总结与翻译规划使用的服务

    private var summaryServiceSection: some View {
        Section {
            Toggle(localizer.t(L.Settings.separateSummaryService), isOn: separateSummaryBinding)
            if !draft.summaryFollowsDefault {
                Picker(localizer.t(L.Settings.serviceInterface), selection: summarySlotEngineBinding) {
                    Text(localizer.t(L.Settings.translationProviderAnthropic)).tag(TranslationEngine.anthropicCompatible)
                    Text(localizer.t(L.Settings.translationProviderOpenAI)).tag(TranslationEngine.openAICompatible)
                    if !draft.summaryEngine.requiresCloudConfiguration {
                        // 旧版本里选过的本机引擎：保留显示，不悄悄改掉。
                        Text(draft.summaryEngine.displayName).tag(draft.summaryEngine)
                    }
                }
                if draft.summaryEngine.requiresCloudConfiguration {
                    summarySlotEditor
                }
            }
        } footer: {
            Text(localizer.t(summaryCanGenerateText
                ? L.Settings.separateSummaryFooter
                : L.Settings.summaryNeedsService))
        }
    }

    private var separateSummaryBinding: Binding<Bool> {
        Binding(
            get: { !draft.summaryFollowsDefault },
            set: { isOn in
                if isOn, !draft.summaryEngine.canGenerateText {
                    draft.summaryEngine = .anthropicCompatible
                }
                draft.summaryFollowsDefault = !isOn
            }
        )
    }

    private var summarySlotEngineBinding: Binding<TranslationEngine> {
        Binding(
            get: { draft.summaryEngine },
            set: { setEngine($0, for: .summary) }
        )
    }
}
