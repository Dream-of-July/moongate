import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 设置窗口的分区。rawValue 同时是 `ViewModel.openSettings(paneID:)` 接受的标识。
enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case downloadOutput
    case subtitlesLanguage
    case translation
    case servicesAccounts
    case storage

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .downloadOutput: return "arrow.down.circle"
        case .subtitlesLanguage: return "captions.bubble"
        case .translation: return "character.bubble"
        case .servicesAccounts: return "person.crop.circle"
        case .storage: return "externaldrive"
        }
    }

    @MainActor
    func title(_ localizer: Localizer) -> String {
        switch self {
        case .general: return localizer.t(L.Settings.paneGeneral)
        case .downloadOutput: return localizer.t(L.Settings.paneDownloads)
        case .subtitlesLanguage: return localizer.t(L.Settings.paneSubtitleOptions)
        case .translation: return localizer.t(L.Settings.paneTranslation)
        case .servicesAccounts: return localizer.t(L.Settings.paneAccounts)
        case .storage: return localizer.t(L.Settings.paneStorage)
        }
    }

    /// 旧版分区标识仍然有效：统一映射到现在的六个分区。
    init?(deepLinkID: String) {
        switch deepLinkID {
        case "general", "updates": self = .general
        case "videoOutput", "downloadOutput": self = .downloadOutput
        case "subtitles", "localSpeech", "subtitlesLanguage": self = .subtitlesLanguage
        case "aiServices", "translation": self = .translation
        case "siteLogin", "servicesAccounts": self = .servicesAccounts
        case "components", "storage": self = .storage
        default: return nil
        }
    }
}

/// 设置窗口里发起的站点登录。
struct SettingsLoginRequest: Identifiable, Equatable {
    let site: String
    var id: String { site }
}

/// 独立设置窗口：左侧分区、右侧分组表单。
/// 草稿只是输入缓冲：普通设置短暂防抖后保存；凭证改动要由明确动作（保存、回车、离开输入框、
/// 切换分区、关闭窗口）提交。各分区的内容在 Settings*Pane.swift 里。
struct SettingsView: View {
    @ObservedObject var model: ViewModel
    @EnvironmentObject var localizer: Localizer
    @ObservedObject var updater: UpdateService
    /// 设置窗口自己负责关闭自己、把主窗口带回来：不依赖主窗口是否开着，
    /// 也不依赖 showSettings 是否和窗口状态一致（从「窗口」菜单或状态恢复打开时它可能是 false）。
    @Environment(\.openWindow) var openWindow
    @Environment(\.dismissWindow) var dismissWindow

    // MARK: 草稿
    @State var draft = AppSettings()
    @State var settingsDraftCoordinator = SettingsDraftCoordinator()
    @State var selectedPane: SettingsPane? = .general

    // MARK: 翻译
    @State var draftRuntimeReadiness: TranslationReadiness?
    @State var draftRuntimeReadinessTask: Task<Void, Never>?
    @State var translationAdvancedExpanded = false

    // MARK: 语音识别
    @State var localASRModelCatalogVersion = 0
    @State var showLocalRecognitionCapability = false
    @State var localRecognitionInstallTask: Task<Void, Never>?
    @State var localRecognitionInstallProgress: Double?
    @State var localRecognitionInstallFailure = false
    @State var localRecognitionInstallCancelling = false
    @State var localRecognitionCapabilityRequest: LocalRecognitionCapabilitySetupRequest?
    /// 启用成功后切到哪种方式：从「启用…」进来且原本是「自动」时保持自动，其余情况是「始终在本机」。
    @State var localRecognitionTargetMode: SubtitleRecognitionMode = .alwaysLocal
    @State var pendingCloudRecognitionTaskID: UUID?
    @FocusState var cloudASRAuthTokenFocused: Bool

    // MARK: 账号
    @State var siteLoginStates: [String: CookieExportVerdict] = [:]
    @State var hasAnySavedLogin = false
    @State var showClearConfirm = false
    @State var settingsLoginRequest: SettingsLoginRequest?
    @State var pendingSignOutSiteKey: String?
    @State var showSignOutConfirm = false

    // MARK: 存储与组件
    @State var storageSizes: [String: Int64] = [:]
    @State var storageCalculating = false
    @State var showDeleteModelsConfirm = false
    @State var showClearCacheConfirm = false
    @State var storageFeedback: String?
    @State var componentStatus: SettingsComponentStatus = .unknown

    init(model: ViewModel) {
        self.model = model
        self._updater = ObservedObject(wrappedValue: model.updater)
    }

    var body: some View {
        lifecycleBound(draftBound(settingsRoot))
    }

    private var settingsRoot: some View {
        // 设置窗口的分区栏始终可见：不提供收起按钮，也不响应「隐藏边栏」。
        NavigationSplitView(columnVisibility: .constant(NavigationSplitViewVisibility.all)) {
            List(SettingsPane.allCases, selection: $selectedPane) { pane in
                settingsPaneRow(pane)
                    .tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            settingsPaneDetail
                .safeAreaInset(edge: .bottom) {
                    settingsNoticeBar
                }
        }
        .frame(minWidth: 760, idealWidth: 820, maxWidth: 860, minHeight: 560, idealHeight: 640)
    }

    /// 草稿与外部状态之间的同步。
    private func draftBound<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: draft) { oldValue, newValue in
                recordDraftChange(from: oldValue, to: newValue)
            }
            .onChange(of: model.settings) { oldValue, newValue in
                absorbExternalSettingsChange(from: oldValue, to: newValue)
            }
            .onChange(of: draft.appLanguage) {
                localizer.setLanguage(AppLanguage(rawValue: draft.appLanguage) ?? .auto)
            }
            .onChange(of: draft.translationTargetLanguage) {
                refreshDraftRuntimeReadiness()
            }
            .onChange(of: draft.preferredSourceLanguage) {
                refreshDraftRuntimeReadiness()
            }
            .onChange(of: selectedPane) {
                // 换分区也算离开了凭证输入框：把被凭证改动暂停的保存一并落盘。
                if settingsDraftCoordinator.requiresExplicitCommit {
                    _ = commitDraftImmediately()
                }
            }
    }

    /// 打开、关闭窗口与来自主窗口的跳转请求。
    private func lifecycleBound<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                // 启动时系统可能只恢复了设置窗口；Dock 图标和通知要靠它打开主窗口。
                MainWindowPresenter.shared.registerSceneOpener { openWindow(id: "main") }
                // 让 showSettings 与窗口一致（从「窗口」菜单或状态恢复打开时没人置过它）。
                if !model.showSettings {
                    model.showSettings = true
                }
                // 打开设置即补齐凭证，使密钥输入框反映已保存的状态、连接检查可用。
                model.hydrateCredentials()
                draft = sanitizeRemovedRecognitionExpertSettings(model.settings)
                // 已经在用单独服务的人，一打开就能看到那几组设置。
                translationAdvancedExpanded = !model.settings.summaryFollowsDefault
                    || (!model.settings.translationFollowsDefault
                        && model.settings.translationEngine.requiresCloudConfiguration
                        && model.settings.aiEngine.requiresCloudConfiguration)
                applyPendingSettingsPane()
                refreshLoginStatus()
                refreshDraftRuntimeReadiness()
                consumePendingLocalRecognitionCapabilityRequest()
                consumePendingCloudRecognitionConfigurationRequest()
            }
            .onChange(of: model.pendingSettingsPaneID) { applyPendingSettingsPane() }
            .onChange(of: model.localRecognitionCapabilitySetupRequest) {
                consumePendingLocalRecognitionCapabilityRequest()
            }
            .onChange(of: model.cloudRecognitionConfigurationRequested) {
                consumePendingCloudRecognitionConfigurationRequest()
            }
            .onChange(of: showLocalRecognitionCapability) { _, isPresented in
                if !isPresented, localRecognitionInstallTask == nil {
                    localRecognitionCapabilityRequest = nil
                }
            }
            .onDisappear {
                draftRuntimeReadinessTask?.cancel()
                // 识别文件的下载进度只在设置里可见；窗口关掉就停止，不让它在后台悄悄继续。
                if localRecognitionInstallTask != nil {
                    cancelLocalRecognitionInstall()
                }
                // 关闭窗口是一个明确的提交动作，也会把被凭证修改暂停的普通保存安全落盘。
                if commitDraftImmediately(), let queueID = pendingCloudRecognitionTaskID {
                    _ = model.refreshQueuedCloudRecognitionCapability(id: queueID)
                    pendingCloudRecognitionTaskID = nil
                }
            }
            .sheet(isPresented: $showLocalRecognitionCapability) {
                LocalRecognitionCapabilitySheet(
                    presentation: localRecognitionCapabilityPresentation,
                    canDismiss: localRecognitionInstallTask == nil && !localRecognitionInstallCancelling,
                    onRecheck: recheckExistingLocalRecognition,
                    onInstall: installRecommendedLocalRecognitionModel,
                    onCancel: cancelLocalRecognitionInstall,
                    onRetry: retryLocalRecognitionInstall,
                    onUseAutomatic: useAutomaticSubtitles,
                    onUseCloud: openCloudRecognitionSettings,
                    onContinueDownloadOnly: continueWithVideoOnly
                )
                .environmentObject(localizer)
            }
            .sheet(item: $settingsLoginRequest, onDismiss: { refreshLoginStatus() }) { request in
                settingsLoginSheet(for: request)
            }
    }

    // MARK: - 草稿保存

    func recordDraftChange(from oldValue: AppSettings, to newValue: AppSettings) {
        let sanitized = sanitizeRemovedRecognitionExpertSettings(newValue)
        // 从 model.settings 同步进草稿的值不是用户修改，绝不能因此把钥匙串里的凭证再写一遍。
        guard model.settings != sanitized else { return }
        settingsDraftCoordinator.record(draftChangeKind(from: oldValue, to: newValue)) {
            persistDraft(newValue)
        }
    }

    func draftChangeKind(from oldValue: AppSettings, to newValue: AppSettings) -> SettingsDraftChange {
        if oldValue.translationAuthToken != newValue.translationAuthToken
            || oldValue.aiAuthToken != newValue.aiAuthToken
            || oldValue.summaryAuthToken != newValue.summaryAuthToken
            || oldValue.cloudASRAuthToken != newValue.cloudASRAuthToken {
            return .sensitive
        }
        return .ordinary
    }

    /// 仅在 coordinator 调度或用户明确动作时把草稿写回 model.settings 并持久化。
    @discardableResult
    func persistDraft(_ newValue: AppSettings) -> Bool {
        let sanitized = sanitizeRemovedRecognitionExpertSettings(newValue)
        guard model.settings != sanitized else { return true }
        model.settings = sanitized
        return model.saveSettings()
    }

    @discardableResult
    func commitDraftImmediately() -> Bool {
        settingsDraftCoordinator.commitImmediately {
            persistDraft(draft)
        }
    }

    /// 接下来的流程（欢迎页、组件安装）出现在主窗口上：先把主窗口带到最前，再关掉设置窗口。
    /// 挂起的动作在这里直接消费，不只靠设置窗口的 onDisappear：它没触发时请求会无声丢掉。
    /// 两处都会调用，但每个请求只会被消费一次。
    func closeSettingsRevealingMainWindow() {
        MainWindowPresenter.shared.show()
        dismissWindow(id: "settings")
        DispatchQueue.main.async {
            model.showSettings = false
            model.consumePendingSettingsActions()
        }
    }

    /// 界面上已经没有的专家项：保持关闭，避免旧配置在看不见的地方继续生效。
    func sanitizeRemovedRecognitionExpertSettings(_ settings: AppSettings) -> AppSettings {
        var sanitized = settings
        sanitized.localASRPreciseModeEnabled = false
        return sanitized
    }

    /// 设置窗口开着时，主窗口也会写设置（记住上次的下载选项、找到识别组件、完成欢迎页）。
    /// 把这些改动并进草稿，否则下一次保存会用旧草稿把它们盖回去。
    func absorbExternalSettingsChange(from oldValue: AppSettings, to newValue: AppSettings) {
        let incoming = sanitizeRemovedRecognitionExpertSettings(newValue)
        let current = sanitizeRemovedRecognitionExpertSettings(draft)
        guard current != incoming else { return }
        if current == sanitizeRemovedRecognitionExpertSettings(oldValue) {
            // 草稿里没有未保存的修改：直接跟上。
            draft = incoming
            return
        }
        draft = Self.mergingExternalChange(into: draft, from: oldValue, to: newValue)
    }

    /// 草稿里还有未保存的修改时，只接收主窗口会写的那几项，其余保持用户正在编辑的值。
    static func mergingExternalChange(
        into draft: AppSettings,
        from oldValue: AppSettings,
        to newValue: AppSettings
    ) -> AppSettings {
        var merged = draft
        if oldValue.lastSubtitleMode != newValue.lastSubtitleMode {
            merged.lastSubtitleMode = newValue.lastSubtitleMode
        }
        if oldValue.lastSubtitleLangs != newValue.lastSubtitleLangs {
            merged.lastSubtitleLangs = newValue.lastSubtitleLangs
        }
        if oldValue.lastPrimarySubtitleTrackID != newValue.lastPrimarySubtitleTrackID {
            merged.lastPrimarySubtitleTrackID = newValue.lastPrimarySubtitleTrackID
        }
        if oldValue.lastOutputFormat != newValue.lastOutputFormat {
            merged.lastOutputFormat = newValue.lastOutputFormat
        }
        if oldValue.lastPreferHDR != newValue.lastPreferHDR {
            merged.lastPreferHDR = newValue.lastPreferHDR
        }
        if oldValue.localASRRuntimePath != newValue.localASRRuntimePath {
            merged.localASRRuntimePath = newValue.localASRRuntimePath
        }
        if oldValue.onboardingCompleted != newValue.onboardingCompleted {
            merged.onboardingCompleted = newValue.onboardingCompleted
        }
        if oldValue.appLanguage != newValue.appLanguage {
            merged.appLanguage = newValue.appLanguage
        }
        if oldValue.translationTargetLanguage != newValue.translationTargetLanguage {
            merged.translationTargetLanguage = newValue.translationTargetLanguage
        }
        if oldValue.translationEngine != newValue.translationEngine {
            merged.translationEngine = newValue.translationEngine
        }
        if oldValue.translationFollowsDefault != newValue.translationFollowsDefault {
            merged.translationFollowsDefault = newValue.translationFollowsDefault
        }
        return merged
    }

    // MARK: - 分区

    func applyPendingSettingsPane() {
        guard let paneID = model.pendingSettingsPaneID else { return }
        model.pendingSettingsPaneID = nil
        if let pane = SettingsPane(deepLinkID: paneID) {
            selectedPane = pane
        }
        // 云端识别的入口沿用旧分区标识，它的设置现在在「字幕」分区：
        // 不论两个请求谁先到，最后都停在那里。
        consumePendingCloudRecognitionConfigurationRequest()
    }

    private var settingsPaneDetail: some View {
        Form {
            switch selectedPane ?? .general {
            case .general:
                generalPane
            case .downloadOutput:
                downloadPane
            case .subtitlesLanguage:
                subtitlesPane
            case .translation:
                translationPane
            case .servicesAccounts:
                accountsPane
            case .storage:
                storagePane
            }
        }
        .formStyle(.grouped)
        .navigationTitle((selectedPane ?? .general).title(localizer))
    }

    private func settingsPaneRow(_ pane: SettingsPane) -> some View {
        let showsUpdateBadge: Bool = pane == .general && updater.updateAvailable
        return Label(pane.title(localizer), systemImage: pane.systemImage)
            .badge(showsUpdateBadge ? 1 : 0)
            .accessibilityLabel(pane.title(localizer))
            .accessibilityValue(showsUpdateBadge ? localizer.t(L.Update.updateAvailableStatus) : "")
    }

    @ViewBuilder
    private var settingsNoticeBar: some View {
        if let notice = model.settingsNotice {
            HStack(spacing: Spacing.md) {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.md)
            .background(.bar)
        }
    }
}
