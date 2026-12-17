import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 设置窗口的五页。rawValue 同时是 `ViewModel.openSettings(paneID:)` 接受的标识。
/// 没有「关于」页：版本和检查更新在「通用」末尾，构建标记在系统关于面板，
/// 版本说明、GitHub 和导出诊断在「帮助」菜单。
enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case subtitlesTranslation
    case recognition
    case servicesAccounts
    case storage

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .subtitlesTranslation: return "captions.bubble"
        case .recognition: return "waveform"
        case .servicesAccounts: return "person.crop.circle"
        case .storage: return "externaldrive"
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
        }
    }

    /// 旧版分区标识仍然有效：统一映射到现在的五页。「关于 / 更新」落到「通用」，更新在那一页末尾。
    init?(deepLinkID: String) {
        switch deepLinkID {
        case "general", "videoOutput", "downloadOutput": self = .general
        case "subtitles", "localSpeech", "subtitlesLanguage", "aiServices", "translation", "subtitlesTranslation":
            self = .subtitlesTranslation
        case "recognition", "recognitionModels": self = .recognition
        case "siteLogin", "servicesAccounts": self = .servicesAccounts
        case "components", "storage": self = .storage
        case "updates", "about": self = .general
        default: return nil
        }
    }
}

/// 设置窗口里发起的站点登录。
struct SettingsLoginRequest: Identifiable, Equatable {
    let site: String
    var startURL: URL? = nil
    var id: String { site }
}

/// 独立设置窗口：左边一栏五页，每页一张系统分组表单。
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
    /// 设置窗口是不是在最前面（成为 key 时为 true）。
    @Environment(\.appearsActive) private var windowAppearsActive

    // MARK: 草稿
    @State var installingVoices = false
    @State var voiceFailure = false
    @State var draft = AppSettings()
    @State var settingsDraftCoordinator = SettingsDraftCoordinator()
    @State var selectedPane: SettingsPane? = .general
    /// 上次看的那一页，跟着窗口场景存（不进 settings.json）。打开时跳转请求优先。
    @SceneStorage("settings.selectedPane") private var lastPaneID: String = SettingsPane.general.rawValue

    // MARK: 翻译
    @State var draftRuntimeReadiness: TranslationReadiness?
    @State var draftRuntimeReadinessTask: Task<Void, Never>?

    // MARK: 语音识别
    @State var localASRModelCatalogVersion = 0
    @State var reviewedModels = ReviewedModel.bundled
    @State var reviewedRuntimePath: String?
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
    /// 添加、删除模型没成功时，在模型列表那一段里说（不在窗口底部）。
    @State var recognitionModelProblem: String?

    // MARK: 账号
    @State var siteLoginStates: [String: CookieSites.AccountStatus] = [:]
    @State var savedSiteKeys: Set<String> = []
    @State var showingOtherLogin = false
    @State var otherLoginAddress = ""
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
    /// 清除缓存没成功时，在那一段里说。成功不另说：数字变成 0 就是回答。
    @State var storageProblem: String?
    @State var downloadsFolderProblem: String?
    /// 下载组件窗和组件详细信息，都开在设置窗口上。
    @State var showComponentSetup = false
    @State var showComponentDetails = false

    // MARK: 通用
    @State var notificationsDeniedBySystem = false

    // MARK: 云端识别
    @State var showCloudRecognitionConfirm = false
    @State var showScreenTextScreenshotConfirm = false
    /// 从任务或添加浮层的「设置云端识别」进来：那一段说一句为什么来这里，直到填好为止。
    @State var showsCloudRecognitionSetupHint = false

    init(model: ViewModel) {
        self.model = model
        self._updater = ObservedObject(wrappedValue: model.updater)
    }

    var body: some View {
        lifecycleBound(draftBound(settingsRoot))
    }

    /// 像系统设置那样左边一栏列出五页（图标加名称），右边是当前页。Window 场景里标签栏式的
    /// TabView 只显示文字，侧边栏式才带图标。宽度固定，高度可在 480–720 之间拉；不能最小化，
    /// 也不能全屏（App.swift 的 defaultSize 同一组数）。窗口标题跟着当前页走。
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
                .badge(pane == .general && updater.updateAvailable ? 1 : 0)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        // 五页总是都看得见，像系统设置：没有收起侧边栏的按钮。
        .toolbar(removing: .sidebarToggle)
        .frame(width: Layout.settingsWidth)
        .frame(minHeight: Layout.settingsMinHeight, idealHeight: Layout.settingsIdealHeight, maxHeight: Layout.settingsMaxHeight)
        .navigationTitle(paneSelection.wrappedValue.title(localizer))
        .windowMinimizeBehavior(.disabled)
        .windowFullScreenBehavior(.disabled)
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
                let language = AppLanguage(rawValue: draft.appLanguage) ?? .auto
                localizer.setLanguage(language)
                // The system translation status line is worded by the core: switch it now
                // (not when the setting is saved) and word the line again.
                CoreL10n.setAppLanguage(language)
                refreshDraftRuntimeReadiness()
            }
            .onChange(of: draft.translationTargetLanguage) {
                refreshDraftRuntimeReadiness()
            }
            .onChange(of: draft.preferredSourceLanguage) {
                refreshDraftRuntimeReadiness()
            }
            .onChange(of: selectedPane) {
                // 保存失败的提示属于刚才那一页的修改；换页就收起。先收起再落盘：
                // 换页这一次保存要是又失败，提示得留着，不能被马上抹掉。
                model.settingsNotice = nil
                // 换分区也算离开了凭证输入框：把被凭证改动暂停的保存一并落盘。
                if settingsDraftCoordinator.requiresExplicitCommit {
                    _ = commitDraftImmediately()
                }
                if let selectedPane {
                    lastPaneID = selectedPane.rawValue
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
                // 先回到上次那一页，再让跳转请求（「设置翻译…」等）覆盖它。
                selectedPane = SettingsPane(rawValue: lastPaneID) ?? .general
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
                    // 「其他方式」只给等着的那个任务用；从设置里直接打开时没有任务。
                    isForTask: activeQueuedCapabilityTaskID != nil,
                    onRecheck: recheckExistingLocalRecognition,
                    onInstall: { installLocalRecognitionModel(id: $0, origin: .capabilitySetup) },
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
            .sheet(isPresented: $showComponentSetup, onDismiss: {
                model.dependencySetupIsForBurning = false
                Task { await model.components.refreshFFmpeg() }
            }) {
                DependencySetupSheet(model: model, onClose: { showComponentSetup = false })
                    .environmentObject(localizer)
            }
            .sheet(isPresented: $showComponentDetails) {
                ComponentDetailsSheet(service: model.components, onDone: { showComponentDetails = false })
                    .environmentObject(localizer)
            }
            // 设置窗口回到前面时重查一遍：可能刚在访达里腾出了空间，或在系统设置里打开了通知。
            // 看的是这个视图自己所在的窗口，不去猜系统给窗口起的标识。
            .onChange(of: windowAppearsActive) { _, isActive in
                guard isActive else { return }
                localASRModelCatalogVersion += 1
                Task { await refreshNotificationPermission() }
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
        // 主窗口的本机识别面板（从任务打开）会启用识别、换模型。
        if oldValue.localASRModelID != newValue.localASRModelID {
            merged.localASRModelID = newValue.localASRModelID
        }
        if oldValue.localASRModelPath != newValue.localASRModelPath {
            merged.localASRModelPath = newValue.localASRModelPath
        }
        if oldValue.localASREnabled != newValue.localASREnabled {
            merged.localASREnabled = newValue.localASREnabled
        }
        if oldValue.subtitleRecognitionMode != newValue.subtitleRecognitionMode {
            merged.subtitleRecognitionMode = newValue.subtitleRecognitionMode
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
                // 按处理顺序：翻译、字幕来源、字幕外观、高级。
                translationPane
                subtitlesPane
                advancedSection
            case .recognition:
                recognitionModelsPane
            case .servicesAccounts:
                accountsPane
            case .storage:
                storagePane
            }
        }
        .formStyle(.grouped)
    }

    /// 有更新时「通用」页（更新在它末尾）带一个标记，读屏也会念出来。
    private func settingsPaneLabel(_ pane: SettingsPane) -> some View {
        let showsUpdateBadge: Bool = pane == .general && updater.updateAvailable
        return Label(pane.title(localizer), systemImage: pane.systemImage)
            .accessibilityLabel(pane.title(localizer))
            .accessibilityValue(showsUpdateBadge ? localizer.t(L.Update.updateAvailableStatus) : "")
    }

    /// 只有一种消息：设置没能保存。别的问题都写在出错的那一段里，成功不另说。
    /// 可以关掉，换页也会收起。
    @ViewBuilder
    private var settingsNoticeBar: some View {
        if let notice = model.settingsNotice {
            HStack(spacing: Spacing.md) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(notice)
                    .font(.callout)
                    .lineLimit(2)
                Spacer()
                Button {
                    model.settingsNotice = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(localizer.t(L.Common.close))
                .help(localizer.t(L.Common.close))
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.md)
        }
    }
}
