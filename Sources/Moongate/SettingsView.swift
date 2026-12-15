import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 设置窗口的六页。rawValue 同时是 `ViewModel.openSettings(paneID:)` 接受的标识。
enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case subtitlesTranslation
    case recognition
    case servicesAccounts
    case storage
    case about

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .subtitlesTranslation: return "captions.bubble"
        case .recognition: return "waveform"
        case .servicesAccounts: return "person.crop.circle"
        case .storage: return "externaldrive"
        case .about: return "info.circle"
        }
    }

    @MainActor
    func title(_ localizer: Localizer) -> String {
        switch self {
        case .general: return localizer.t(L.Settings.paneGeneral)
        case .subtitlesTranslation: return localizer.t(L.Settings.paneSubtitlesTranslation)
        case .recognition: return localizer.t(L.Models.paneTitle)
        case .servicesAccounts: return localizer.t(L.Settings.paneAccounts)
        case .storage: return localizer.t(L.Settings.paneStorageComponents)
        case .about: return localizer.t(L.Settings.aboutSection)
        }
    }

    /// 旧版分区标识仍然有效：统一映射到现在的六页。
    init?(deepLinkID: String) {
        switch deepLinkID {
        case "general", "videoOutput", "downloadOutput": self = .general
        case "subtitles", "localSpeech", "subtitlesLanguage", "aiServices", "translation", "subtitlesTranslation":
            self = .subtitlesTranslation
        case "recognition", "recognitionModels": self = .recognition
        case "siteLogin", "servicesAccounts": self = .servicesAccounts
        case "components", "storage": self = .storage
        case "updates", "about": self = .about
        default: return nil
        }
    }
}

/// 设置窗口里发起的站点登录。
struct SettingsLoginRequest: Identifiable, Equatable {
    let site: String
    var id: String { site }
}

/// 独立设置窗口：顶部六个标签页，每页一张系统分组表单。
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

    // MARK: 语音识别
    @State var localASRModelCatalogVersion = 0
    @State var showLocalRecognitionCapability = false
    /// 识别文件的下载归应用所有，不随设置窗口结束；这里只是观察它。
    @ObservedObject var localRecognitionDownload = LocalRecognitionModelDownload.shared
    @State var localRecognitionCapabilityRequest: LocalRecognitionCapabilitySetupRequest?
    /// 启用成功后切到哪种方式：从「启用…」进来且原本是「自动」时保持自动，其余情况是「始终在本机」。
    @State var localRecognitionTargetMode: SubtitleRecognitionMode = .alwaysLocal
    @State var pendingCloudRecognitionTaskID: UUID?
    @FocusState var cloudASRAuthTokenFocused: Bool
    /// 「语音识别」页的模型列表，在后台读出；删除前先确认。
    @StateObject var recognitionModels = RecognitionModelList()
    @State var pendingModelDeletion: RecognitionModelRow?
    @State var modelImportInProgress = false
    @State var modelLinkImport: RecognitionModelLinkImport?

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
    @State var downloadsFolderProblem: String?

    // MARK: 云端识别
    @State var showCloudRecognitionConfirm = false
    @State var showScreenTextScreenshotConfirm = false

    init(model: ViewModel) {
        self.model = model
        self._updater = ObservedObject(wrappedValue: model.updater)
    }

    var body: some View {
        lifecycleBound(draftBound(settingsRoot))
    }

    private var settingsRoot: some View {
        TabView(selection: paneSelection) {
            ForEach(SettingsPane.allCases) { pane in
                Tab(value: pane) {
                    settingsPaneForm(pane)
                        // 提示条是一条「栏」：系统在它后面给表单加滚动边缘效果，不用自己铺底色。
                        .safeAreaBar(edge: .bottom) {
                            settingsNoticeBar
                        }
                } label: {
                    settingsPaneLabel(pane)
                }
                .badge(pane == .about && updater.updateAvailable ? 1 : 0)
            }
        }
        .frame(minWidth: 640, idealWidth: 700, maxWidth: 820, minHeight: 520, idealHeight: 620)
    }

    /// 标签页总得选中一页；旧的可选值仍保留，方便跳转请求直接赋值。
    private var paneSelection: Binding<SettingsPane> {
        Binding(
            get: { selectedPane ?? .general },
            set: { selectedPane = $0 }
        )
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
                applyPendingSettingsPane()
                refreshLoginStatus()
                refreshDraftRuntimeReadiness()
                reattachLocalRecognitionDownload()
                // 后台先读好模型列表，切到「语音识别」页时不用再等。
                recognitionModels.reload(directoryURL: localASRModelStoreURL)
                consumePendingLocalRecognitionCapabilityRequest()
                consumePendingCloudRecognitionConfigurationRequest()
            }
            .onChange(of: localRecognitionDownload.phase) { oldPhase, _ in
                localRecognitionDownloadPhaseChanged(from: oldPhase)
            }
            .onChange(of: model.pendingSettingsPaneID) { applyPendingSettingsPane() }
            .onChange(of: model.localRecognitionCapabilitySetupRequest) {
                consumePendingLocalRecognitionCapabilityRequest()
            }
            .onChange(of: model.cloudRecognitionConfigurationRequested) {
                consumePendingCloudRecognitionConfigurationRequest()
            }
            .onChange(of: showLocalRecognitionCapability) { _, isPresented in
                if !isPresented, !localRecognitionDownload.isRunning {
                    localRecognitionCapabilityRequest = nil
                }
            }
            .onDisappear {
                draftRuntimeReadinessTask?.cancel()
                // 识别文件的下载不随窗口结束：关掉设置后继续下完，只有「取消下载」会停。
                localRecognitionDownload.detach()
                // 关闭窗口是一个明确的提交动作，也会把被凭证修改暂停的普通保存安全落盘。
                if commitDraftImmediately(), let queueID = pendingCloudRecognitionTaskID {
                    _ = model.refreshQueuedCloudRecognitionCapability(id: queueID)
                    pendingCloudRecognitionTaskID = nil
                }
            }
            .sheet(isPresented: $showLocalRecognitionCapability) {
                LocalRecognitionCapabilitySheet(
                    presentation: localRecognitionCapabilityPresentation,
                    // 下载中可以关掉面板，进度留在设置里；只有正在取消时要等它收尾。
                    canDismiss: localRecognitionDownload.phase != .cancelling,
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
        // 云端识别的入口沿用旧分区标识，它的设置现在在「字幕与翻译」：
        // 不论两个请求谁先到，最后都停在那里。
        consumePendingCloudRecognitionConfigurationRequest()
    }

    private func settingsPaneForm(_ pane: SettingsPane) -> some View {
        Form {
            switch pane {
            case .general:
                generalPane
            case .subtitlesTranslation:
                subtitlesPane
                translationPane
            case .recognition:
                recognitionModelsPane
            case .servicesAccounts:
                accountsPane
            case .storage:
                storagePane
            case .about:
                aboutPane
            }
        }
        .formStyle(.grouped)
    }

    /// 有更新时「关于」页带一个标记，读屏也会念出来。
    private func settingsPaneLabel(_ pane: SettingsPane) -> some View {
        let showsUpdateBadge: Bool = pane == .about && updater.updateAvailable
        return Label(pane.title(localizer), systemImage: pane.systemImage)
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
        }
    }
}
