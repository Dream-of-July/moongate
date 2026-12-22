import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 设置里的「翻译服务」只有这几种选择。更细的引擎区分由 App 自己决定，不让人去选。
enum SettingsTranslationProvider: String, CaseIterable, Identifiable {
    /// 在这台 Mac 上已确认可用的翻译里选，从不调用 API。
    case automatic
    /// 这台 Mac 自带的系统翻译，不需要账号。
    case apple
    /// 这台 Mac 上的 Apple Intelligence 模型，不需要账号。
    case appleIntelligence
    /// 使用 Anthropic 接口的 API 服务。
    case anthropic
    /// 使用 OpenAI 接口的 API 服务。
    case openAI

    var id: String { rawValue }

    /// 设置里列出的服务。本机的几种总在其中：能不能用由下面那行状态如实说明。
    static let offered: [SettingsTranslationProvider] = [.automatic, .apple, .appleIntelligence, .anthropic, .openAI]

    var localizationKey: String {
        switch self {
        case .automatic: return L.Settings.translationProviderAutomatic
        case .apple: return L.Settings.translationProviderApple
        case .appleIntelligence: return L.Settings.translationProviderAppleIntelligence
        case .anthropic: return L.Settings.translationProviderAnthropic
        case .openAI: return L.Settings.translationProviderOpenAI
        }
    }

    /// API 服务对应的引擎；本机的几种没有。
    var apiEngine: TranslationEngine? {
        switch self {
        case .automatic, .apple, .appleIntelligence: return nil
        case .anthropic: return .anthropicCompatible
        case .openAI: return .openAICompatible
        }
    }

    /// 本机翻译对应的路线；API 服务没有。
    var localPreference: SubtitleTranslationPreference? {
        switch self {
        case .automatic: return .automatic
        case .apple: return .system
        case .appleIntelligence: return .appleIntelligence
        case .anthropic, .openAI: return nil
        }
    }

    init(localPreference: SubtitleTranslationPreference) {
        switch localPreference {
        case .automatic: self = .automatic
        case .appleIntelligence: self = .appleIntelligence
        case .system, .configuredAPI: self = .apple
        }
    }

    init?(apiEngine: TranslationEngine) {
        switch apiEngine {
        case .anthropicCompatible:
            self = .anthropic
        case .openAICompatible:
            self = .openAI
        case .appleTranslationLowLatency:
            return nil
        }
    }
}

/// 界面上能编辑的两组服务字段：平时是主服务；主服务不是 API 服务、而字幕翻译单独配了
/// API 服务时是字幕翻译那一组。总结（翻译规划）那一组不再单独编辑，只能改回跟随主服务。
enum SettingsServiceSlot: Equatable {
    case main
    case translation
}

// MARK: - 翻译

extension SettingsView {
    /// 「字幕与翻译」的第一段：从添加浮层点「设置翻译…」进来的人，第一眼看到的就是翻译服务。
    /// 只有一个服务编辑框。以前另配过的字幕翻译服务、翻译规划服务仍然有效：
    /// 在「高级」里各显示一行，点「改用主服务」才改回跟随，已填的内容照旧保存。
    @ViewBuilder
    var translationPane: some View {
        translationServiceSection
    }

    // MARK: 一个翻译服务

    private var translationServiceSection: some View {
        Section {
            targetLanguagePicker
            Picker(selection: translationProviderBinding) {
                ForEach(offeredTranslationProviders) { provider in
                    Text(localizer.t(provider.localizationKey)).tag(provider)
                }
            } label: {
                Label(localizer.t(L.Settings.translationService), systemImage: "character.bubble")
            }
            if selectedTranslationProvider.apiEngine == nil {
                appleTranslationStatusRow
            } else {
                primaryServiceEditor
            }
            platformSubtitlesPicker
        } header: {
            Text(localizer.t(L.Settings.translationSection))
        } footer: {
            // 本机翻译不用说明（选项名已经写着「本机」）；「自动」说清它不会用 API，API 服务说一句密钥存在哪里。
            if selectedTranslationProvider == .automatic {
                Text(localizer.t(L.Settings.translationAutomaticFooter))
            } else if selectedTranslationProvider.apiEngine != nil {
                Text(localizer.t(L.Settings.translationServiceFooter))
            }
        }
    }

    var offeredTranslationProviders: [SettingsTranslationProvider] { SettingsTranslationProvider.offered }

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
        guard effectiveEngine.requiresCloudConfiguration else {
            return SettingsTranslationProvider(localPreference: draft.subtitleTranslationPreference)
        }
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
            draft.localSubtitleSelection = nil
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
        } else if let preference = provider.localPreference {
            // 本机翻译只接管字幕翻译。已保存的 API 服务原样保留，总结等功能继续用它。
            draft.selectSubtitleTranslation(preference)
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
            commitDraft: commitDraftImmediately,
            commitDraftOnFocusLoss: commitDraftOnNavigation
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
            commitDraft: commitDraftImmediately,
            commitDraftOnFocusLoss: commitDraftOnNavigation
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
            case .some(.needsRuntimeVerification),
                 .some(.unsupportedLanguagePair),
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
        case .unsupportedLanguagePair:
            return 1
        case .needsRuntimeVerification:
            return 2
        case .needsLanguageDownload:
            return 3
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

    // MARK: 视频自带译文语言的字幕

    /// 视频自带翻译目标语言的人工字幕时：每次询问、直接用、还是照常翻译。决定花不花钱，所以在翻译这一段。
    private var platformSubtitlesPicker: some View {
        Picker(selection: $draft.platformTargetSubtitleChoice) {
            Text(localizer.t(L.PlatformSubtitles.settingAsk)).tag(PlatformTargetSubtitlePreference.ask)
            Text(localizer.t(L.PlatformSubtitles.settingUsePlatform)).tag(PlatformTargetSubtitlePreference.usePlatform)
            Text(localizer.t(L.PlatformSubtitles.settingAITranslate)).tag(PlatformTargetSubtitlePreference.aiTranslate)
        } label: {
            Label(localizer.t(
                L.PlatformSubtitles.settingTitle,
                PlatformSubtitleWording.languageName(draft.translationTargetLanguage, localizer: localizer)
            ), systemImage: "text.bubble")
            Text(localizer.t(L.PlatformSubtitles.settingFooter))
        }
    }

    // MARK: 高级：视频语言、翻译规划、画面翻译、以前另配的服务

    /// 页面最后一段，少数人用：每项自己带一行说明，不另开 sheet。
    var advancedSection: some View {
        Section {
            translationBehaviorSection
            screenTextJudgementPicker
            if showsSeparateServicesSection {
                separateServicesSection
            }
        } header: {
            Text(localizer.t(L.Settings.advancedSection))
        }
    }

    @ViewBuilder
    private var translationBehaviorSection: some View {
        Picker(selection: $draft.preferredSourceLanguage) {
            ForEach(ViewModel.sourceLanguagePreferenceOptions) { option in
                Text(preferredSourceLanguageLabel(option.code)).tag(option.code)
            }
        } label: {
            // 「自动（推荐）」已经说明什么时候不用改，不再另写一行。
            Text(localizer.t(L.Settings.defaultSourceLanguage))
        }
        if usesTranslationPlanning {
            Toggle(isOn: $draft.smartTranslationPromptsEnabled) {
                Text(localizer.t(L.Settings.smartTranslationPrompts))
                Text(localizer.t(summaryCanGenerateText
                    ? L.Settings.translationPlanningHelp
                    : L.Settings.translationPlanningNeedsService))
            }
            .disabled(!summaryCanGenerateText && !draft.smartTranslationPromptsEnabled)
        }
    }

    /// 「自动」和 Apple Intelligence 只在本机逐句翻译，从不用翻译规划；开关留着原来的值。
    private var usesTranslationPlanning: Bool {
        ![.automatic, .appleIntelligence].contains(draft.subtitleTranslationPreference)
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

    // MARK: 以前另配的服务

    /// 主服务是 API 服务、而字幕翻译另用一组时；或翻译规划不跟随主服务时。
    private var showsSeparateServicesSection: Bool {
        showsSeparateTranslationNotice || showsSeparateSummaryNotice
    }

    private var showsSeparateTranslationNotice: Bool {
        selectedTranslationProvider.apiEngine != nil && primaryServiceSlot == .main && hasSeparateTranslationService
    }

    /// 只在翻译规划开着时才有意义：它是唯一用到这组服务的地方。
    private var showsSeparateSummaryNotice: Bool {
        !draft.summaryFollowsDefault && draft.smartTranslationPromptsEnabled && usesTranslationPlanning
    }

    @ViewBuilder
    private var separateServicesSection: some View {
        if showsSeparateTranslationNotice {
            LabeledContent(localizer.t(L.Settings.separateTranslationInUse)) {
                Button(localizer.t(L.Settings.useMainService)) {
                    draft.translationFollowsDefault = true
                    refreshDraftRuntimeReadiness()
                }
            }
        }
        if showsSeparateSummaryNotice {
            LabeledContent(localizer.t(L.Settings.separateSummaryInUse)) {
                Button(localizer.t(L.Settings.useMainService)) {
                    draft.summaryFollowsDefault = true
                }
            }
        }
    }
}
