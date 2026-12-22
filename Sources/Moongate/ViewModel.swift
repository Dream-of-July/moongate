import AppKit
import Combine
import Foundation
#if canImport(MoongateCore)
import MoongateCore
#endif

// `ChineseSubtitleMode` lives in MoongateCore (Pipeline/ChineseSubtitleMode.swift).

struct SourceLanguagePreferenceOption: Identifiable, Hashable {
    let code: String
    var id: String { code }
}

/// The user-facing source of a local subtitle capability request. Keeping a
/// queued task id here lets the Settings-hosted sheet resolve that one task
/// instead of silently changing only future-download defaults.
enum LocalRecognitionCapabilitySetupRequest: Equatable {
    case defaults
    case queuedTask(UUID)

    var queuedTaskID: UUID? {
        guard case .queuedTask(let id) = self else { return nil }
        return id
    }
}

/// A recovery choice made from the local-recognition capability sheet for a
/// deferred task. These are outcomes a person can understand; model/runtime
/// details remain in the capability implementation.
enum QueuedRecognitionFallback: Equatable {
    case platformSubtitles
    case cloudRecognition
    case videoOnly
}

@MainActor
final class ViewModel: ObservableObject {

    /// 解析阶段：只剩「空闲 / 正在解析链接」。下载之后的流水线全部交给 QueueManager。
    enum Stage {
        case idle
        case resolving
    }

    @Published var stage: Stage = .idle
    /// 原声语言偏好。启动时取自全局设置，传给每个新任务。
    @Published var readySourceLanguagePreference: String = "auto"
    var readySourceLanguageIntent: SourceLanguageIntent {
        get { Self.sourceLanguageIntent(from: readySourceLanguagePreference) }
        set { readySourceLanguagePreference = Self.sourceLanguagePreference(from: newValue) }
    }
    /// 启动时（ViewModel 实例化前）读取持久化的界面语言，供 App 在 init 注入 Localizer。
    /// 仅一次性磁盘读取（非子进程），可安全用于 @StateObject 初始化。
    static var persistedAppLanguage: String { AppSettings.load(readCredentials: false).appLanguage }

    private static func localASRGeneratorSettingsChanged(_ old: AppSettings, _ new: AppSettings) -> Bool {
        old.localASREnabled != new.localASREnabled
            || old.localASRRuntimePath != new.localASRRuntimePath
            || old.localASRModelPath != new.localASRModelPath
            || old.localASRModelID != new.localASRModelID
            || old.localASRPreciseModeEnabled != new.localASRPreciseModeEnabled
            || old.localASRSidecarRuntimePath != new.localASRSidecarRuntimePath
            || old.localASRSidecarModelPath != new.localASRSidecarModelPath
            || old.localASRVADModelPath != new.localASRVADModelPath
    }

    private static func cloudASRGeneratorSettingsChanged(_ old: AppSettings, _ new: AppSettings) -> Bool {
        old.cloudASREnabled != new.cloudASREnabled
            || old.cloudASRConsentAccepted != new.cloudASRConsentAccepted
            || old.cloudASRBaseURL != new.cloudASRBaseURL
            || old.cloudASRModel != new.cloudASRModel
            || old.cloudASRAuthToken != new.cloudASRAuthToken
    }

    /// 启动时不读 Keychain 凭证（避免首次启动弹授权）；首次真正需要凭证时由 hydrateCredentials() 补齐。
    /// 默认空设置仅作占位，init 会立刻用 load(readCredentials: false) 覆盖。
    @Published var settings = AppSettings() {
        didSet {
            CoreL10n.sync(from: settings)
            // The log masks the tokens the app holds right now (memory only).
            DiagnosticSecrets.shared.update(settings.credentialValues)
            queue.syncConcurrency(from: settings)
            if Self.localASRGeneratorSettingsChanged(oldValue, settings) {
                queue.syncLocalASRGenerator(from: settings)
                queue.syncCloudASRGenerator(from: settings)
            }
            if Self.cloudASRGeneratorSettingsChanged(oldValue, settings) {
                queue.syncCloudASRGenerator(from: settings)
            }
            refreshTranslationRuntimeReadiness()
        }
    }
    @Published var showSettings = false
    @Published var pendingSettingsPaneID: String?
    /// Bumped on every `openSettings` call. The main window opens (or raises) the
    /// Settings window on each change, even while `showSettings` is already true
    /// and the window sits behind the main window.
    @Published private(set) var settingsWindowRequest: Int = 0
    /// A transient request from a queue/library recovery action. The Settings
    /// view consumes it once and presents the user-facing capability sheet.
    @Published var localRecognitionCapabilitySetupRequest: LocalRecognitionCapabilitySetupRequest?
    /// A waiting task that needs recognition on this Mac: its capability sheet opens on the
    /// main window, where the task is, instead of sending the person to Settings.
    @Published var localRecognitionTaskSetupID: UUID?
    /// A queued cloud-recognition recovery needs the service editor, not the
    /// local capability sheet. Preserve the originating task until Settings
    /// saves the service snapshot back into that queued configuration.
    @Published var cloudRecognitionConfigurationRequestQueueID: UUID?
    @Published var cloudRecognitionConfigurationRequested = false
    /// 非 nil 时弹出站点 Cookie 捕获窗（值为站点 host，如 "youtube.com"）
    @Published var loginSite: String? {
        didSet {
            if oldValue != nil, loginSite == nil {
                addRecoveryDidEnd(wasLogin: true)
            }
        }
    }
    /// Cookie 捕获窗的起始 URL；nil 时使用该站点默认入口。
    @Published var loginStartURL: URL?
    /// 一键安装依赖的弹层
    @Published var showDependencySetup = false {
        didSet {
            guard oldValue != showDependencySetup else { return }
            if !showDependencySetup {
                addRecoveryDidEnd(wasLogin: false)
            }
        }
    }
    /// 设置窗口底部那一条：只用来说设置没能保存。别的提示写在出错的那一段里。
    @Published var settingsNotice: String?
    /// The editor's failed draft survives closing Settings, in memory only.
    @Published private(set) var settingsDraftRecovery = SettingsDraftRecovery()
    /// 下载组件窗是为了把字幕压进画面才打开的：窗里多说一句为什么要完整版 ffmpeg。
    @Published var dependencySetupIsForBurning = false
    /// 主窗口的一条警告（轻提示）。设置窗口关着时，添加浮层里的保存失败靠它让人看到。
    var showMainWindowWarning: ((String) -> Void)?
    /// 入队成功后的一行轻提示（如「已加入队列」）
    @Published var enqueueNotice: String?
    /// 批量粘贴多链接时的进度文案（解析中显示，如「批量解析中（2/5）」）
    @Published var batchStatusText: String?
    /// 正在解析第几条链接。「新建下载」据此显示「正在解析 2/3…」。
    @Published private(set) var newDownloadProgress: NewDownloadProgress?
    /// 资料库交给添加入口的链接（如「重新下载」）。添加入口出现时取走。只在内存里，不持久化。
    @Published private(set) var newDownloadCarryover: NewDownloadCarryover?
    /// 添加队列里某些卡片在等的登录或组件修复。窗口关闭且修好了，就把这些卡片各重试一次。
    private var pendingAddRecovery: PendingAddRecovery?
    /// 修复窗关闭后等多久再判断结果：登录完成的后续动作与关窗动画都在这之后才结束。测试里设为 0。
    var addRecoveryHandoffDelayNanoseconds: UInt64 = 450_000_000
    /// 判断修复是否成功时读的两样外部状态。测试里换成假的，不碰真实文件。
    var addRecoveryProbes = AddRecoveryProbes.live
    @Published private(set) var runtimeTranslationReadiness: TranslationReadiness?
    private var runtimeTranslationReadinessContext: TranslationContext?

    /// 并发下载队列，贯穿整个 App 生命周期。
    let queue: QueueManager
    /// 远程更新器贯穿主界面与设置页；发现新版后用于设置按钮红点提示。
    let updater: UpdateService
    /// App-managed yt-dlp and deno, shared with the download queue and the add queue.
    let components: ComponentService
    /// Writes the launch-time "welcome page done" flag. Tests replace it so they never
    /// touch the real settings file.
    var persistLaunchSettings: (AppSettings) throws -> Void = { try ViewModel.writeLaunchSettings($0) }

    /// The launch write: settings.json only, never the credential store. Settings loaded at
    /// launch carry no tokens (`load(readCredentials: false)`); a full `save()` would read
    /// those empty tokens as removals and wipe the stored ones.
    nonisolated static func writeLaunchSettings(
        _ settings: AppSettings,
        supportDirectory: URL = AppSettings.supportDirectory,
        settingsFileURL: URL = AppSettings.settingsFileURL
    ) throws {
        try settings.saveExcludingCredentials(supportDirectory: supportDirectory, settingsFileURL: settingsFileURL)
    }
    private let engine: any DownloadEngine
    private let runtimeReadinessEvaluator: any TranslationRuntimeReadinessEvaluating
    private var runtimeReadinessTask: Task<Void, Never>?
    private var parseTask: Task<Void, Never>?
    /// 设置窗里点了「登录 ××」：先收起设置 sheet，再由其 onDismiss 弹出登录窗
    private var pendingLoginSite: String?
    /// 队列中登录类失败项触发的登录：登录成功后据此重试该站点全部失败项。nil 表示非队列触发。
    private var pendingQueueLoginSite: String?
    /// 设置窗里点了「配置依赖」：先收起设置 sheet，再由其 onDismiss 弹出依赖配置窗
    private var pendingDependencySetup = false
    /// 代际令牌：reset / 取消后，旧解析任务的回调全部作废
    private var session = 0

    /// 凭证是否已从安全存储补齐（见 hydrateCredentials）。启动时为 false，首次需要时置 true。
    private var credentialsHydrated = false

    init(
        engine: any DownloadEngine = makeDefaultEngine(),
        queue: QueueManager? = nil,
        updater: UpdateService? = nil,
        components: ComponentService? = nil,
        runtimeReadinessEvaluator: any TranslationRuntimeReadinessEvaluating = AppleRuntimeReadinessEvaluator()
    ) {
        let initialSettings = Self.sanitizedForThisMac(AppSettings.load(readCredentials: false))
        self.settings = initialSettings
        DiagnosticSecrets.shared.update(initialSettings.credentialValues)
        self.readySourceLanguagePreference = initialSettings.preferredSourceLanguage
        self.engine = engine
        let initialLocalASRGenerator = LocalASRGeneratorFactory.make(settings: initialSettings)
        self.queue = queue ?? QueueManager(
            engine: engine,
            localASRGenerator: initialLocalASRGenerator,
            cloudASRGenerator: CloudASRGeneratorFactory.make(
                settings: initialSettings,
                localASRGenerator: initialLocalASRGenerator
            ),
            localASRRunProvider: { settings in
                LocalASRGeneratorFactory.make(settings: settings)
            },
            cloudASRRunProvider: { settings, localASRGenerator in
                CloudASRGeneratorFactory.make(
                    settings: settings,
                    localASRGenerator: localASRGenerator
                )
            },
            completionNotifier: SystemQueueCompletionNotifier(settingsProvider: { AppSettings.load(readCredentials: false) })
        )
        // The Mac's Settings no longer offer concurrency, encoder or burn-size choices:
        // run with the automatic values (the stored ones stay as they are for Windows).
        self.queue.usesAutomaticMediaHandling = true
        self.queue.syncConcurrency(from: initialSettings)
        self.updater = updater ?? UpdateService()
        // nil: component management is off (tests). The app passes `.standard()`.
        self.components = components ?? .disabled
        if self.components.isEnabled {
            self.queue.components = self.components
        }
        self.updater.followOpenTasks(in: self.queue)
        self.runtimeReadinessEvaluator = runtimeReadinessEvaluator
        self.updater.prepareForUpdateUI = { [weak self] in
            self?.dismissSheetsForUpdateUI()
        }
        CoreL10n.sync(from: settings)
        // Every retry route (library, login completion, local recognition)
        // goes through the queue; refresh service settings there once.
        self.queue.retrySettingsRefresher = { [weak self] taskSettings in
            guard let self else { return taskSettings }
            self.hydrateCredentials()
            return self.refreshingServiceSettings(of: taskSettings)
        }
        // A task already running or waiting froze its settings when it was added;
        // switching to text only afterwards still has to stop its screenshots.
        self.queue.screenshotUploadAllowed = { [weak self] in
            self?.settings.effectiveScreenTextJudgement == .textWithScreenshots
        }
        // The same for the lyrics: turning 参考公开歌词 off stops tasks already on their way.
        self.queue.lyricsReferenceAllowed = { [weak self] in
            self?.settings.lyricsReferenceEnabled == true
        }
    }

    /// 首次真正需要 API 凭证（打开设置 / 开始下载翻译 / 总结）时，从 Keychain 补齐 Token。
    /// 启动时刻意不读，避免首次启动还没用到 API 就弹 Keychain 授权；幂等，仅读一次。
    /// 注意：必须在任何会写回设置（保存）之前调用，否则会把空 Token 写盖掉安全存储里的值。
    func hydrateCredentials() {
        guard !credentialsHydrated else { return }
        credentialsHydrated = true
        settings = Self.sanitizedForThisMac(AppSettings.load(readCredentials: true))
    }

    /// Settings this Mac no longer offers stay off, so an old file cannot switch them on
    /// where nobody can see them. The precise-mode sidecar has no controls any more, and with
    /// it on but no sidecar set up, local recognition would silently stop working.
    /// The key still decodes; the next save writes it back as off, as Settings always did.
    static func sanitizedForThisMac(_ settings: AppSettings) -> AppSettings {
        var sanitized = settings
        sanitized.localASRPreciseModeEnabled = false
        return sanitized
    }

    // MARK: - 派生状态

    var isParsing: Bool {
        switch stage {
        case .resolving: return true
        case .idle: return false
        }
    }

    // MARK: - 行为

    func onAppear() {
        markWelcomeCompletedIfNeeded()
        startComponentMaintenance()
        checkForUpdatesIfNeeded()
        refreshTranslationRuntimeReadiness()
    }

    func checkForUpdatesIfNeeded() {
        // 后台更新检查由 Sparkle 的自动调度驱动（Info.plist 的 SUEnableAutomaticChecks +
        // SUScheduledCheckInterval=86400）。之前这里调用的 updater.check(silent:true) 实为 no-op，
        // 既不真正检查、注释又声称会检查，已删除——显式检查仍由更新区的「检查更新」按钮触发。
    }

    func dismissSheetsForUpdateUI() {
        showSettings = false
    }

    /// 默认的下载根目录（下载/Moongate）。M5 之前的资料库记录都相对于它；
    /// 记录里没写 rootPath 的版本仍在这里找文件。
    static var appDownloadsDirectory: URL { DownloadsFolder.defaultURL }

    /// 新下载和导入现在放在哪里：设置里选过的文件夹，没选过就是默认位置。
    var downloadsDirectory: URL { DownloadsFolder.current(for: settings) }

    /// 真要开始一批新下载或导入时用的文件夹：再查一次选过的文件夹（不新建），
    /// 拔掉的硬盘、删掉的文件夹或手改设置指到不该放的地方时回到默认位置，
    /// 并给出一句说明（nil 表示照常用选的文件夹）。
    func downloadsFolderForNewWork() -> (folder: URL, notice: String?) {
        let choice = DownloadsFolder.folderForNewWork(settings: settings)
        let notice = choice.unavailable.map {
            CoreL10n.t(L.Download.noticeSaveLocationUnavailable, DownloadsFolder.displayPath($0))
        }
        return (choice.folder, notice)
    }

    /// 下载目的地：放在当前的下载位置下；多文件任务再按视频标题建子文件夹。
    static func destinationDirectory(forTitle title: String, multiFile: Bool, root: URL) -> URL {
        guard multiFile else { return root }
        return root.appendingPathComponent(sanitizedFolderName(title), isDirectory: true)
    }

    /// 标题转安全文件夹名：去路径分隔/控制字符、截长、去结尾点号（兼容 Windows）。
    static func sanitizedFolderName(_ title: String) -> String {
        var name = title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:\0").union(.newlines))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count > 80 {
            name = String(name.prefix(80)).trimmingCharacters(in: .whitespaces)
        }
        while name.hasSuffix(".") { name.removeLast() }
        return name.isEmpty ? CoreL10n.t(L.Main.defaultVideoFolderName) : name
    }

    /// 从粘贴文本里提取全部 http(s) 链接，保序去重。
    /// 按 `http(s)://` 锚点切分而非只按空白：单行输入框粘贴多行时换行可能被吞掉、
    /// 多条链接首尾相接，按空白分隔会整段当成一条导致「只解析出一个地址」。
    static func extractURLs(from input: String) -> [String] {
        var seen = Set<String>()
        var urls: [String] = []
        guard let regex = urlExtractionRegex else { return [] }
        let ns = input as NSString
        for match in regex.matches(in: input, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: match.range)
            let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: ",;，；、。.)）]》〉>」』\"'"))
            guard let url = URL(string: token),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil,
                  seen.insert(token).inserted else { continue }
            urls.append(token)
        }
        return urls
    }

    // MARK: - 新建下载

    /// 「新建下载」的唯一入口：逐条解析链接并立即开始下载，返回结构化结果。
    /// 成功的链接已经在跑；没能开始的链接连同原因和修复方式一起返回，由 Sheet 留在输入框里。
    func startNewDownloads(
        from text: String,
        configuration: QueuedProcessingConfiguration
    ) async -> NewDownloadResult {
        var result = NewDownloadResult()
        let urls = Self.extractURLs(from: text)
        guard !urls.isEmpty else {
            result.issues = [
                NewDownloadIssue(
                    url: "",
                    host: "",
                    reason: CoreL10n.t(L.Download.noUsableLinks),
                    recovery: .none,
                    keepsLink: false
                ),
            ]
            return result
        }
        guard !isParsing else {
            result.issues = urls.map { url in
                Self.keptLinkIssue(
                    url: url,
                    reason: CoreL10n.t(L.Download.failureBusy),
                    kind: .other,
                    recovery: .retry
                )
            }
            return result
        }
        // 立即开始会冻结一份设置快照；必须先补齐凭证，否则翻译会拿到空 Token。
        hydrateCredentials()
        let mode = configuration.subtitleMode
        if burnerComponentMissing(for: mode) {
            // 不再静默返回：把缺的组件说清楚，链接原样保留，装好后自动继续。
            // Typed: only an ffmpeg that can burn subtitles fixes this (the Homebrew sheet),
            // never the app's yt-dlp/deno repair, even when a plain ffmpeg is installed.
            result.issues = urls.map { url in
                Self.keptLinkIssue(
                    url: url,
                    reason: CoreL10n.t(L.Download.failureSubtitleComponentMissing),
                    kind: .componentMissing,
                    recovery: .components,
                    componentProblem: .subtitleRenderer
                )
            }
            return result
        }
        let work = launchBatch(
            urls,
            mode: mode,
            queuedConfiguration: configuration,
            libraryItemID: nil,
            libraryVersionID: nil
        )
        guard let finished = await work.value else {
            result.wasCancelled = true
            return result
        }
        return finished
    }

    /// 剪贴板里的 http(s) 链接，一行一个；没有则返回 nil。只在用户打开「新建下载」时读取。
    func clipboardLinksForNewDownload() -> String? {
        guard let clip = NSPasteboard.general.string(forType: .string) else { return nil }
        let urls = Self.extractURLs(from: clip)
        return urls.isEmpty ? nil : urls.joined(separator: "\n")
    }

    /// 资料库把要重新下载的链接交给添加入口：打开时原样带入，由用户选好方式后才开始。
    /// 文本里没有 http(s) 链接时什么也不做。
    func presentNewDownload(prefilledWith text: String) {
        let links = Self.extractURLs(from: text)
        guard !links.isEmpty else { return }
        newDownloadCarryover = NewDownloadCarryover(text: links.joined(separator: "\n"))
        NotificationCenter.default.post(name: AppWorkspaceCommand.newDownloadRequested, object: nil)
    }

    /// The fix a failed card in the add queue asks for. Components here means ffmpeg from
    /// Homebrew: yt-dlp and deno are repaired by the app itself (`AddQueue.repairComponents`).
    enum AddRecovery: Equatable, Sendable {
        case login(site: String, url: URL?)
        case components
    }

    /// What deciding "the fix worked" reads from outside the view model.
    struct AddRecoveryProbes {
        /// The modification date of the site's cookie file, or nil.
        var loginJarStamp: @MainActor (_ site: String, _ url: URL?) -> Date?
        var requiredComponentsPresent: @MainActor () -> Bool

        static var live: AddRecoveryProbes {
            AddRecoveryProbes(
                loginJarStamp: { site, url in ViewModel.loginJarStamp(site: site, url: url) },
                requiredComponentsPresent: { DependencySetup.missing.isEmpty }
            )
        }
    }

    /// 添加队列的卡片点了「登录」或「检查组件」（缺 ffmpeg）：记下哪些卡片在等这次修复，然后打开既有的登录窗或组件窗。
    /// 窗口关闭后，修好了就调用 `retry` 把这些卡片各重试一次；没修好卡片原样留着。
    func beginAddRecovery(
        _ recovery: AddRecovery,
        entryIDs: [UUID],
        retry: @escaping @MainActor ([UUID]) -> Void
    ) {
        var jarStamp: Date?
        if case .login(let site, let url) = recovery {
            jarStamp = addRecoveryProbes.loginJarStamp(site, url)
        }
        pendingAddRecovery = PendingAddRecovery(
            recovery: recovery,
            jarStamp: jarStamp,
            loginRetrySignal: queue.loginRetrySignal,
            entryIDs: entryIDs,
            retry: retry
        )
        switch recovery {
        case .login(let site, let url):
            openLoginForQueueItem(site: site, loginURL: url)
        case .components:
            showDependencySetup = true
        }
    }

    /// 添加入口取走带入的链接后调用，避免同一份内容被带入两次。
    func consumeNewDownloadCarryover() {
        newDownloadCarryover = nil
    }

    private struct PendingAddRecovery {
        let recovery: AddRecovery
        /// 登录前该站点验证信息文件的修改时间；登录后变了就说明保存成功。只比较时间，不读内容。
        let jarStamp: Date?
        let loginRetrySignal: Int
        let entryIDs: [UUID]
        let retry: @MainActor ([UUID]) -> Void

        var isLogin: Bool {
            if case .login = recovery { return true }
            return false
        }
    }

    /// 登录窗或组件窗关闭后：修复成功时把在等的卡片各重试一次。
    private func addRecoveryDidEnd(wasLogin: Bool) {
        guard let pending = pendingAddRecovery, pending.isLogin == wasLogin else { return }
        pendingAddRecovery = nil
        let delay = addRecoveryHandoffDelayNanoseconds
        Task { @MainActor [weak self] in
            // 登录完成的后续动作（loginCompleted 在关窗之后才重试队列）与关窗动画都在这之后才结束。
            try? await Task.sleep(nanoseconds: delay)
            guard let self, self.addRecoverySucceeded(pending) else { return }
            pending.retry(pending.entryIDs)
        }
    }

    private func addRecoverySucceeded(_ pending: PendingAddRecovery) -> Bool {
        switch pending.recovery {
        case .components:
            // 缺 ffmpeg：装齐即算修好。
            return addRecoveryProbes.requiredComponentsPresent()
        case .login(let site, let url):
            // loginCompleted() 会让队列重试登录类失败项；取消登录则不会。
            if queue.loginRetrySignal != pending.loginRetrySignal { return true }
            return addRecoveryProbes.loginJarStamp(site, url) != pending.jarStamp
        }
    }

    /// 与登录窗写入的是同一个文件（短链、嵌入域名都归到已注册站点的 jar）。
    static func loginJarStamp(site: String, url: URL?) -> Date? {
        let knownKey: String? = CookieSites.knownSite(site: site, failedURL: url)?.key
        guard let key = knownKey ?? CookieSites.dynamicKey(forHost: site) else {
            return nil
        }
        let path = AppSettings.siteCookieFileURL(key).path
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return attributes?[.modificationDate] as? Date
    }

    private static func keptLinkIssue(
        url: String,
        title: String? = nil,
        reason: String,
        detail: String? = nil,
        kind: LinkFailureKind,
        recovery: NewDownloadIssue.Recovery,
        componentProblem: ComponentProblem? = nil,
        failure: MoongateCore.Failure? = nil
    ) -> NewDownloadIssue {
        NewDownloadIssue(
            url: url,
            host: LinkFailureClassifier.displayHost(for: url),
            title: title,
            reason: reason,
            detail: detail,
            kind: kind,
            recovery: recovery,
            keepsLink: true,
            componentProblem: componentProblem,
            failure: failure
        )
    }

    /// The reprocess source video is gone: today's sentence, classified as a missing file.
    static func sourceVideoMissing() -> ClassifiedError {
        ClassifiedError(
            failure: MoongateCore.Failure(kind: .fileMissing),
            legacy: .analyzeFailed(CoreL10n.t(L.Download.reprocessSourceVideoMissing))
        )
    }

    /// 把解析阶段的错误变成一条人能看懂、能处理的原因。绝不带出 Cookie、Token 或本机完整路径。
    static func newDownloadIssue(for error: Error, urlString: String, title: String?) -> NewDownloadIssue {
        // The engine throws a ClassifiedError at the tool boundary; it carries today's MoongateError.
        guard let moongateError = error.legacyMoongateError else {
            let detail = LinkFailureClassifier.sanitizedReason(error.localizedDescription)
            return keptLinkIssue(
                url: urlString,
                title: title,
                reason: detail.isEmpty ? CoreL10n.t(L.Download.failureUnknown) : detail,
                kind: .other,
                recovery: .retry
            )
        }
        switch moongateError {
        case .loginRequired(let site):
            return keptLinkIssue(
                url: urlString,
                title: title,
                reason: CoreL10n.t(L.Download.failureLoginRequired, site),
                kind: .loginRequired,
                recovery: .login(site: site, url: URL(string: urlString)),
                failure: error.moongateFailure
            )
        case .siteCookieRequired(let site, let failedURL, let reason):
            // 这句原因是 App 自己写的完整说明，放宽长度上限，避免被截成半句。
            let detail = LinkFailureClassifier.sanitizedReason(reason, limit: 320)
            return keptLinkIssue(
                url: urlString,
                title: title,
                reason: detail.isEmpty ? CoreL10n.t(L.Download.failureLoginRequired, site) : detail,
                kind: .loginRequired,
                recovery: .login(site: site, url: URL(string: failedURL) ?? URL(string: urlString)),
                failure: error.moongateFailure
            )
        case .binaryNotFound(let name):
            // The component's name is a tool name: it goes to the detail, not the sentence.
            return keptLinkIssue(
                url: urlString,
                title: title,
                reason: CoreL10n.t(L.Download.failureComponentsNeeded),
                detail: name,
                kind: .componentMissing,
                recovery: .components,
                failure: error.moongateFailure
            )
        case .sniffFailed(let diagnostic):
            return newDownloadIssue(
                diagnostic: diagnostic,
                failure: error.moongateFailure,
                fallbackKind: .unsupported,
                urlString: urlString,
                title: title
            )
        case .analyzeFailed(let diagnostic):
            return newDownloadIssue(
                diagnostic: diagnostic,
                failure: error.moongateFailure,
                fallbackKind: .other,
                urlString: urlString,
                title: title
            )
        default:
            return newDownloadIssue(
                diagnostic: moongateError.localizedDescription,
                failure: error.moongateFailure,
                fallbackKind: .other,
                urlString: urlString,
                title: title
            )
        }
    }

    /// `failure` is the engine's classification of the raw output; its kind decides the
    /// sentence and the recovery. With one, the text is the downloader's own output: the
    /// card says the app's sentence and the text goes to the detail (tooltip, diagnostics).
    /// Without one (the app's own sniff sentences, a failed launch) the sentence is shown
    /// as it is, never re-classified by its text.
    private static func newDownloadIssue(
        diagnostic: String,
        failure: MoongateCore.Failure?,
        fallbackKind: LinkFailureKind,
        urlString: String,
        title: String?
    ) -> NewDownloadIssue {
        let classified = failure?.kind.linkFailureKind ?? .other
        let kind = classified == .other ? fallbackKind : classified
        let sanitized = LinkFailureClassifier.sanitizedReason(diagnostic)
        let detail: String? = sanitized.isEmpty ? nil : sanitized
        let reason: String
        let recovery: NewDownloadIssue.Recovery
        var shownDetail: String? = detail
        switch kind {
        case .network:
            reason = CoreL10n.t(L.Download.failureNetwork)
            recovery = .retry
        case .componentMissing:
            reason = CoreL10n.t(L.Download.failureComponentsNeeded)
            recovery = .components
        case .componentOutdated:
            reason = CoreL10n.t(L.Download.failureComponentOutdated)
            recovery = .components
        case .unsupported:
            // 嗅探阶段给出的已经是写给人看的句子；下载器的原始报错则换成统一说法。
            if failure == nil, classified == .other, let detail {
                reason = detail
                shownDetail = nil
            } else {
                reason = CoreL10n.t(L.Download.failureUnsupported)
            }
            recovery = .none
        case .loginRequired, .other:
            if failure == nil, let detail {
                reason = detail
                shownDetail = nil
            } else {
                reason = CoreL10n.t(L.Download.failureUnknown)
            }
            recovery = .retry
        }
        return keptLinkIssue(
            url: urlString,
            title: title,
            reason: reason,
            detail: shownDetail,
            kind: kind,
            recovery: recovery,
            failure: failure
        )
    }

    /// 已加入但还不能开始的任务（本机或云端识别没准备好）：给出原因和直达的设置入口。
    private static func blockedStartIssue(
        for item: QueueManager.QueueItem,
        urlString: String
    ) -> NewDownloadIssue {
        // The task's own card says what is missing; the notice only says it waits.
        let status = item.statusText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reason = status.isEmpty
            ? CoreL10n.t(L.Download.noticeRecognitionNotReady)
            : CoreL10n.t(L.Download.noticeWaitingForSetup)
        let recovery: NewDownloadIssue.Recovery = item.request.subtitleSourcePolicy == .cloudASR
            ? .cloudRecognition(queueID: item.id)
            : .localRecognition(queueID: item.id)
        return NewDownloadIssue(
            url: urlString,
            host: LinkFailureClassifier.displayHost(for: urlString),
            title: item.title,
            reason: reason,
            recovery: recovery,
            keepsLink: false
        )
    }

    /// 给资料库提示条用的一句话结果。
    static func batchSummary(for result: NewDownloadResult) -> String? {
        var parts: [String] = []
        if result.startedCount > 0 {
            parts.append(CoreL10n.t(L.Main.batchAdded, result.startedCount))
        }
        if result.duplicateCount > 0 {
            parts.append(CoreL10n.t(L.Main.batchDuplicateCount, result.duplicateCount))
        }
        // Each link keeps its reason on its own card.
        let failures = result.issues.filter(\.keepsLink)
        if !failures.isEmpty {
            parts.append(CoreL10n.t(L.Main.batchFailedCount, failures.count))
        }
        if let attention = result.issues.first(where: { !$0.keepsLink }) {
            parts.append(attention.reason)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Restarts an interrupted library version as a fresh pipeline run. This
    /// deliberately uses the same durable item/version identity, but does not
    /// claim to resume an in-memory process from a previous app launch.
    func restartInterruptedLibraryItem(_ item: MoongateCore.LibraryItem) {
        guard let version = item.latestVersion,
              version.processing.state == .interrupted else {
            return
        }
        guard let source = item.source, source.supportsRestart else {
            enqueueNotice = CoreL10n.t(L.Download.restartSourceUnsupported)
            return
        }
        let sourceURL = source.urlString
        guard !sourceURL.isEmpty else {
            enqueueNotice = CoreL10n.t(L.Download.restartSourceMissing)
            return
        }

        hydrateCredentials()
        let persisted = version.processing.configuration
        var configuration = QueuedProcessingConfiguration.defaults(from: settings)
        if let quality = persisted.quality, !quality.isEmpty {
            configuration.quality = quality
        }
        if let outputFormat = persisted.outputFormat.flatMap(OutputFormat.init(rawValue:)) {
            configuration.outputFormat = outputFormat
        }
        if let subtitleMode = persisted.subtitleMode.flatMap(ChineseSubtitleMode.init(rawValue:)) {
            configuration.subtitleMode = subtitleMode
        }
        configuration.subtitleSourcePolicy = queuedSubtitlePolicy(
            from: persisted.subtitleSource,
            fallback: configuration.subtitleSourcePolicy
        )
        if let targetLanguage = persisted.targetLanguage, !targetLanguage.isEmpty {
            configuration.targetLanguage = targetLanguage
        }
        if let transcriptionModel = persisted.transcriptionModel, !transcriptionModel.isEmpty {
            configuration.transcriptionModel = transcriptionModel
        }
        if let translationModel = persisted.translationModel, !translationModel.isEmpty {
            configuration.translationModel = translationModel
        }
        if let subtitleStyle = persisted.subtitleStyle.flatMap(SubtitleStyle.init(rawValue:)) {
            configuration.subtitleStyle = subtitleStyle
        }

        processBatch(
            [sourceURL],
            queuedConfiguration: configuration,
            libraryItemID: item.id,
            libraryVersionID: version.id
        )
    }

    @discardableResult
    func startQueuedTask(id: UUID) -> Bool {
        hydrateCredentials()
        guard let item = queue.items.first(where: { $0.id == id }),
              item.stage == .queued else {
            return false
        }
        let settingsWithCredentials = refreshingServiceSettings(of: item.settings)
        guard queue.updateQueuedConfiguration(
            id: id,
            request: item.request,
            mode: item.chineseMode,
            settings: settingsWithCredentials
        ) else {
            return false
        }
        return queue.start(id: id)
    }

    @discardableResult
    func startAllQueuedTasks() -> Int {
        let queuedIDs = queue.items.filter { $0.stage == .queued }.map(\.id)
        return queuedIDs.reduce(into: 0) { count, id in
            if startQueuedTask(id: id) { count += 1 }
        }
    }

    /// `keepsSourceSubtitle`: the options sheet's "subtitle file, no translation";
    /// nil keeps what the task had.
    @discardableResult
    func updateQueuedTaskConfiguration(
        id: UUID,
        configuration: LibraryProcessingConfiguration,
        keepsSourceSubtitle: Bool? = nil
    ) -> Bool {
        guard let item = queue.items.first(where: { $0.id == id }),
              item.stage == .queued else {
            return false
        }
        let sourcePolicy = queuedSubtitlePolicy(
            from: configuration.subtitleSource,
            fallback: item.request.subtitleSourcePolicy
        )
        let subtitleMode = ChineseSubtitleMode(rawValue: configuration.subtitleMode ?? "") ?? item.chineseMode
        let queuedConfiguration = QueuedProcessingConfiguration(
            quality: configuration.quality ?? item.request.formatID,
            outputFormat: OutputFormat(rawValue: configuration.outputFormat ?? "") ?? item.request.outputFormat,
            subtitleMode: subtitleMode,
            subtitleSourcePolicy: sourcePolicy,
            targetLanguage: configuration.targetLanguage ?? item.settings.translationTargetLanguage,
            transcriptionModel: configuration.transcriptionModel ?? item.settings.localASRModelID,
            translationModel: configuration.translationModel
                ?? (item.settings.translationFollowsDefault ? item.settings.aiModel : item.settings.translationModel),
            subtitleStyle: SubtitleStyle(rawValue: configuration.subtitleStyle ?? "") ?? item.settings.subtitleStyle,
            // An untouched "subtitle file, no translation" task keeps its subtitle.
            keepsSourceSubtitle: subtitleMode == .off && (keepsSourceSubtitle ?? Self.keepsSourceSubtitle(item)),
            screenText: item.settings.screenTextEnabled,
            glosses: item.settings.glossesEnabled
        )
        return updateQueuedTaskConfiguration(id: id, configuration: queuedConfiguration)
    }

    @discardableResult
    private func updateQueuedTaskConfiguration(
        id: UUID,
        configuration: QueuedProcessingConfiguration
    ) -> Bool {
        guard let item = queue.items.first(where: { $0.id == id }),
              item.stage == .queued else {
            return false
        }
        let picksSource = configuration.picksSubtitleSource
        // A task edited to "video only" asks for no subtitle at all; it still
        // remembers which one it had, so switching back picks the same one.
        let subtitleTrack = queuedSubtitleTrack(for: configuration, from: item.request)
            ?? (picksSource ? Self.rememberedSubtitleTrack(item.request, choices: item.info.subtitles) : nil)
        let pickedTrack = picksSource ? subtitleTrack : nil
        var subtitleTracks = pickedTrack.map { [$0] } ?? []
        var subtitleLangs = pickedTrack?.sourceKind == .manual ? [pickedTrack!.languageCode] : []
        let autoSubtitleLangs = pickedTrack?.sourceKind == .platformAuto ? [pickedTrack!.languageCode] : []
        let taskSettings = configuration.applying(to: item.settings)
        // The video's own target-language subtitle follows the edit, as a new task plans it.
        if configuration.picksSubtitleSource, let subtitleTrack,
           let target = Self.queuedPlatformTargetTrack(
               source: subtitleTrack,
               choices: availableSubtitleChoices(for: item.info),
               mode: configuration.subtitleMode,
               settings: taskSettings,
               previous: item.request
           ) {
            subtitleTracks.append(target)
            subtitleLangs.append(target.languageCode)
        }
        let request = DownloadRequest(
            url: item.request.url,
            videoID: item.request.videoID,
            // 切回「最佳」要回到解析时的首选档位，而不是沿用上一次手选的限高档。
            formatID: configuration.quality == "best"
                ? (item.info.formats.first?.id ?? item.request.formatID)
                : configuration.quality,
            subtitleLangs: subtitleLangs,
            autoSubtitleLangs: autoSubtitleLangs,
            subtitleTracks: subtitleTracks,
            primarySubtitleTrackID: subtitleTrack?.id ?? item.request.primarySubtitleTrackID,
            preferredSubtitleLanguageCode: subtitleTrack?.languageCode ?? item.request.preferredSubtitleLanguageCode,
            sourceLanguageIntent: item.request.sourceLanguageIntent,
            subtitleSourcePolicy: configuration.subtitleSourcePolicy,
            importedSubtitleFileURL: item.request.importedSubtitleFileURL,
            destinationDirectory: item.request.destinationDirectory,
            preferredTitle: item.request.preferredTitle,
            preferHDR: item.request.preferHDR,
            outputFormat: configuration.outputFormat
        )
        return queue.updateQueuedConfiguration(
            id: id,
            request: request,
            mode: configuration.subtitleMode,
            settings: taskSettings
        )
    }

    /// The platform target track an edited queued task keeps, re-planned from the edit
    /// like a new task (`plannedSubtitleTracks`). The same track keeps the answer the
    /// task already had; another target language is planned afresh from the task's own
    /// preference; nil when the video has nothing in it or no translation is needed.
    nonisolated static func queuedPlatformTargetTrack(
        source: SubtitleChoice,
        choices: [SubtitleChoice],
        mode: ChineseSubtitleMode,
        settings: AppSettings,
        previous request: DownloadRequest
    ) -> SubtitleChoice? {
        let candidate = PlatformTargetSubtitle.requestedTracks(
            source: source,
            choices: choices,
            targetLanguageCode: settings.translationTargetLanguage,
            mode: mode,
            preference: .ask
        ).tracks.dropFirst().first
        if let candidate, let previous = request.platformTargetTrack, let use = request.platformTargetUse,
           candidate.id == previous.id {
            return PlatformTargetSubtitle.marked(
                candidate, use: use, aiFallbackAllowed: request.platformTargetAllowsAIFallback
            )
        }
        return plannedSubtitleTracks(source: source, choices: choices, mode: mode, settings: settings)
            .tracks.dropFirst().first
    }

    /// Applies a recovery choice to one deferred task only. It never changes
    /// the default for future downloads, so a person can safely recover a
    /// single row from the capability sheet.
    @discardableResult
    func applyQueuedRecognitionFallback(
        id: UUID,
        fallback: QueuedRecognitionFallback
    ) -> Bool {
        guard let item = queue.items.first(where: { $0.id == id }),
              item.stage == .queued else {
            return false
        }

        var configuration = queuedProcessingConfiguration(for: item)
        switch fallback {
        case .platformSubtitles:
            configuration.subtitleSourcePolicy = .forcePlatform
            configuration.transcriptionModel = nil
        case .cloudRecognition:
            configuration.subtitleSourcePolicy = .cloudASR
            configuration.transcriptionModel = nil
        case .videoOnly:
            configuration.subtitleMode = .off
            configuration.keepsSourceSubtitle = false
            configuration.subtitleSourcePolicy = .autoBest
            configuration.transcriptionModel = nil
            configuration.translationModel = nil
        }
        let wasWaiting = Self.isWaitingForSetup(item)
        let updated = updateQueuedTaskConfiguration(id: id, configuration: configuration)
        return startAfterSetup(id: id, wasWaiting: wasWaiting, updated: updated)
    }

    /// The capability itself is global, but a deferred queue snapshot is
    /// intentionally frozen until an explicit update. Once the person enables
    /// local recognition, copy the verified settings into the originating task
    /// so its existing force-local choice can really start.
    @discardableResult
    func refreshQueuedLocalRecognitionCapability(id: UUID) -> Bool {
        guard let item = queue.items.first(where: { $0.id == id }),
              item.stage == .queued else {
            return false
        }
        var taskSettings = item.settings
        taskSettings.localASREnabled = settings.localASREnabled
        taskSettings.localASRRuntimePath = settings.localASRRuntimePath
        taskSettings.localASRModelID = settings.localASRModelID
        taskSettings.localASRModelPath = settings.localASRModelPath
        taskSettings.localASRVADModelPath = settings.localASRVADModelPath
        taskSettings.subtitleRecognitionMode = settings.subtitleRecognitionMode
        let wasWaiting = Self.isWaitingForSetup(item)
        let updated = queue.updateQueuedConfiguration(
            id: id,
            request: item.request,
            mode: item.chineseMode,
            settings: refreshingServiceSettings(of: taskSettings)
        )
        return startAfterSetup(id: id, wasWaiting: wasWaiting, updated: updated)
    }

    @discardableResult
    func refreshQueuedCloudRecognitionCapability(id: UUID) -> Bool {
        guard let item = queue.items.first(where: { $0.id == id }),
              item.stage == .queued else {
            return false
        }
        var taskSettings = item.settings
        taskSettings.cloudASREnabled = settings.cloudASREnabled
        taskSettings.cloudASRConsentAccepted = settings.cloudASRConsentAccepted
        taskSettings.cloudASRBaseURL = settings.cloudASRBaseURL
        taskSettings.cloudASRModel = settings.cloudASRModel
        taskSettings.cloudASRAuthToken = settings.cloudASRAuthToken
        let wasWaiting = Self.isWaitingForSetup(item)
        let updated = queue.updateQueuedConfiguration(
            id: id,
            request: item.request,
            mode: item.chineseMode,
            settings: refreshingServiceSettings(of: taskSettings)
        )
        return startAfterSetup(id: id, wasWaiting: wasWaiting, updated: updated)
    }

    /// 队列在启动时因识别能力缺失把条目留在「待开始」，并写下原因。
    private static func isWaitingForSetup(_ item: QueueManager.QueueItem) -> Bool {
        guard item.isDeferredDraft else { return false }
        let status = item.statusText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !status.isEmpty
    }

    /// 条目是因为缺少识别能力才没开始的：修好之后直接开始，不需要再点一次「开始」。
    /// 仍未就绪时队列会重新写回原因，条目保持可修复状态。
    private func startAfterSetup(id: UUID, wasWaiting: Bool, updated: Bool) -> Bool {
        if updated, wasWaiting {
            // startQueuedTask 会补齐凭证并把最新 Token 写进任务快照后再启动。
            _ = startQueuedTask(id: id)
        }
        return updated
    }

    private func queuedProcessingConfiguration(
        for item: QueueManager.QueueItem
    ) -> QueuedProcessingConfiguration {
        QueuedProcessingConfiguration(
            quality: item.request.formatID,
            outputFormat: item.request.outputFormat,
            subtitleMode: item.chineseMode,
            subtitleSourcePolicy: item.request.subtitleSourcePolicy,
            targetLanguage: item.settings.translationTargetLanguage,
            transcriptionModel: item.settings.localASRModelID,
            translationModel: item.settings.translationFollowsDefault
                ? item.settings.aiModel
                : item.settings.translationModel,
            subtitleStyle: item.settings.subtitleStyle,
            keepsSourceSubtitle: Self.keepsSourceSubtitle(item),
            screenText: item.settings.screenTextEnabled,
            glosses: item.settings.glossesEnabled
        )
    }

    /// A task without subtitle processing that still has a subtitle source:
    /// "subtitle file, no translation".
    /// The video's own subtitle a task asked for before it was edited to
    /// "video only", found again among the video's subtitles by its id.
    nonisolated static func rememberedSubtitleTrack(
        _ request: DownloadRequest, choices: [SubtitleChoice]
    ) -> SubtitleChoice? {
        guard request.requestedSubtitleTracks.isEmpty, let id = request.primarySubtitleTrackID else { return nil }
        return choices.first { $0.id == id }
    }

    static func keepsSourceSubtitle(_ item: QueueManager.QueueItem) -> Bool {
        item.chineseMode == .off && item.request.primarySubtitleTrack != nil
    }

    /// Brings a task snapshot up to date with the current translation/AI
    /// service setup and credentials while keeping the task's own choices
    /// (subtitle outcome, target language, style, quality, recognition).
    private func refreshingServiceSettings(of taskSettings: AppSettings) -> AppSettings {
        QueuedProcessingConfiguration.refreshingServiceSettings(of: taskSettings, from: settings)
    }

    private func queuedSubtitlePolicy(
        from persistedSource: String?,
        fallback: SubtitleSourcePolicy
    ) -> SubtitleSourcePolicy {
        guard let kind = persistedSource.flatMap(SubtitleSourceKind.init(rawValue:)) else {
            return fallback
        }
        switch kind {
        case .localASR: return .forceLocalASR
        case .cloudASR: return .cloudASR
        case .importedFile: return .importedFile
        case .manual, .platformAuto, .hlsManifest: return .forcePlatform
        }
    }

    private func queuedSubtitleTrack(
        for configuration: QueuedProcessingConfiguration,
        from request: DownloadRequest
    ) -> SubtitleChoice? {
        let sourceLanguage = request.primarySubtitleTrack?.languageCode
            ?? request.preferredSubtitleLanguageCode
            ?? "auto"
        switch configuration.subtitleSourcePolicy {
        case .forceLocalASR, .preferLocalASR, .compareLocalASR:
            return request.subtitleTracks.first(where: { $0.sourceKind == .localASR })
                ?? SubtitleChoice(
                    languageCode: sourceLanguage,
                    label: CoreL10n.t(L.Download.localRecognitionTrack),
                    sourceKind: .localASR,
                    provider: "whisper.cpp",
                    variant: "queued"
                )
        case .cloudASR:
            return SubtitleChoice(
                languageCode: sourceLanguage,
                label: CoreL10n.t(L.Download.cloudRecognitionTrack),
                sourceKind: .cloudASR,
                provider: "cloud-asr",
                variant: "queued"
            )
        case .importedFile:
            return request.subtitleTracks.first(where: { $0.sourceKind == .importedFile })
        case .forcePlatform, .preferPlatform:
            // Never the video's own target-language subtitle: that one is the translation.
            return request.subtitleTracks.first(where: {
                ($0.sourceKind == .manual || $0.sourceKind == .platformAuto || $0.sourceKind == .hlsManifest)
                    && $0.metadata[PlatformTargetSubtitle.roleKey] != PlatformTargetSubtitle.roleValue
            })
        case .autoBest:
            return request.primarySubtitleTrack
        }
    }

    // 每个字符既非空白、也不是下一条链接的开头（负向前瞻保证相接的链接被切开）。
    private static let urlExtractionRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)https?://(?:(?!https?://)\S)+"#
    )

    /// 批量模式：逐个解析（多候选页取第一个，即页面主视频），按给定配置立即开始。
    /// 字幕处理开启时自动挑一条字幕作翻译源（真实字幕优先）。
    private func processBatch(
        _ urls: [String],
        queuedConfiguration: QueuedProcessingConfiguration,
        libraryItemID: UUID? = nil,
        libraryVersionID: UUID? = nil
    ) {
        let mode = queuedConfiguration.subtitleMode
        guard dependenciesReady(for: mode) else { return }
        _ = launchBatch(
            urls,
            mode: mode,
            queuedConfiguration: queuedConfiguration,
            libraryItemID: libraryItemID,
            libraryVersionID: libraryVersionID
        )
    }

    /// 开始一轮解析并返回承载结果的任务。`parseTask` 只是它的可取消外壳，
    /// 这样 cancelParse / 新一轮解析都能立刻打断仍在进行的网络请求。
    private func launchBatch(
        _ urls: [String],
        mode: ChineseSubtitleMode,
        queuedConfiguration: QueuedProcessingConfiguration,
        libraryItemID: UUID?,
        libraryVersionID: UUID?
    ) -> Task<NewDownloadResult?, Never> {
        session += 1
        let token = session
        enqueueNotice = nil
        stage = .resolving
        let currentSettings = queuedConfiguration.applying(to: settings)
        let sourcePolicy = queuedConfiguration.subtitleSourcePolicy
        parseTask?.cancel()
        let work = Task<NewDownloadResult?, Never> { [self] in
            await self.resolveAndStart(
                urls,
                token: token,
                mode: mode,
                queuedConfiguration: queuedConfiguration,
                currentSettings: currentSettings,
                sourcePolicy: sourcePolicy,
                libraryItemID: libraryItemID,
                libraryVersionID: libraryVersionID
            )
        }
        parseTask = Task {
            await withTaskCancellationHandler {
                _ = await work.value
            } onCancel: {
                work.cancel()
            }
        }
        return work
    }

    /// 逐条解析并立即开始。返回 nil 表示这一轮已被取消或被新的解析取代。
    private func resolveAndStart(
        _ urls: [String],
        token: Int,
        mode: ChineseSubtitleMode,
        queuedConfiguration: QueuedProcessingConfiguration,
        currentSettings: AppSettings,
        sourcePolicy: SubtitleSourcePolicy,
        libraryItemID: UUID?,
        libraryVersionID: UUID?
    ) async -> NewDownloadResult? {
        var result = NewDownloadResult()
        var translationSetupReason: String?
        let saveLocation = downloadsFolderForNewWork()
        for (index, urlString) in urls.enumerated() {
            guard token == session else { return nil }
            batchStatusText = CoreL10n.t(L.Main.batchParsing, index + 1, urls.count)
            newDownloadProgress = NewDownloadProgress(current: index + 1, total: urls.count)
            var knownTitle: String?
            do {
                let found = try await engine.resolveCandidates(for: urlString)
                guard token == session else { return nil }
                guard let candidate = found.first else { throw MoongateError.sniffFailed("") }
                if !candidate.title.isEmpty, candidate.title != urlString {
                    knownTitle = candidate.title
                }
                var info = try await engine.analyze(url: candidate.url)
                guard token == session else { return nil }
                if candidate.kind == .pageMain || candidate.kind == .directFile,
                   !candidate.title.isEmpty, candidate.title != info.title {
                    info = VideoInfo(
                        sourceURL: info.sourceURL, videoID: info.videoID, title: candidate.title,
                        durationText: info.durationText, thumbnailURL: info.thumbnailURL,
                        uploader: info.uploader, detectedLanguageCode: info.detectedLanguageCode,
                        description: info.description,
                        formats: info.formats, subtitles: info.subtitles,
                        platformSubtitleHint: info.platformSubtitleHint
                    )
                }
                knownTitle = info.title
                guard let preferred = info.formats.first?.id else {
                    throw MoongateError.analyzeFailed(CoreL10n.t(L.Main.noAvailableFormat))
                }
                let quality = queuedConfiguration.quality
                let formatID = quality != "best" ? quality : preferred
                if queue.hasOpenDuplicate(
                    videoID: info.videoID, sourceURL: info.sourceURL, formatID: formatID
                ) {
                    result.duplicateCount += 1
                    continue
                }
                // 字幕处理开启时自动选一条推荐语言；同语言内仍由 track 排序决定人工/自动/本地源。
                var subtitleLangs: [String] = []
                var autoSubtitleLangs: [String] = []
                var subtitleTracks: [SubtitleChoice] = []
                var primarySubtitleTrackID: String?
                let sourceDecision = self.subtitleSourceDecision(
                    for: info,
                    targetLanguage: currentSettings.translationTargetLanguage,
                    sourcePolicy: sourcePolicy,
                    preferredSourceLanguageCode: currentSettings.preferredSourceLanguage
                )
                let configuredCloudASRTrack: SubtitleChoice? = sourcePolicy == .cloudASR
                    ? SubtitleChoice(
                        languageCode: effectiveSourceLanguagePreference(for: info),
                        label: CoreL10n.t(L.Download.cloudRecognitionTrack),
                        sourceKind: .cloudASR,
                        provider: "cloud-asr",
                        variant: "queued"
                    )
                    : nil
                // "Subtitle file, no translation" runs with mode off but still
                // needs a subtitle source; the pipeline keeps it as the result.
                let picksSubtitleSource = queuedConfiguration.picksSubtitleSource
                if picksSubtitleSource,
                   let sub = configuredCloudASRTrack ?? sourceDecision.selectedTrack {
                    subtitleTracks = [sub]
                    primarySubtitleTrackID = sub.id
                    if sub.sourceKind == .platformAuto {
                        autoSubtitleLangs = [sub.languageCode]
                    } else if sub.sourceKind == .manual {
                        subtitleLangs = [sub.languageCode]
                    }
                    // 视频自带目标语言的人工字幕时一并下载，按设置标好这个任务怎么用它。
                    let planned = Self.plannedSubtitleTracks(
                        source: sub,
                        choices: self.availableSubtitleChoices(for: info),
                        mode: mode,
                        settings: currentSettings
                    )
                    for target in planned.tracks.dropFirst() {
                        subtitleTracks.append(target)
                        subtitleLangs.append(target.languageCode)
                    }
                }
                // Using the video's own subtitle needs no translation service.
                let usesPlatformTranslation = subtitleTracks.contains {
                    $0.metadata[PlatformTargetSubtitle.useKey] == PlatformTargetSubtitleUse.platform.rawValue
                }
                // 翻译没准备好不拦下载：视频照常开始，原因随结果交给界面说明并给出设置入口。
                if translationSetupReason == nil, !usesPlatformTranslation, shouldRequireTranslationReadiness(
                    for: mode,
                    info: info,
                    subtitleLangs: subtitleLangs,
                    autoSubtitleLangs: autoSubtitleLangs
                ) {
                    let translationContext = currentSettings.makeTranslationContext(
                        sourceLanguage: subtitleTracks.first?.languageCode
                    )
                    translationSetupReason = await translationNotReadyReason(
                        for: mode,
                        settings: currentSettings,
                        context: translationContext
                    )
                    guard token == session else { return nil }
                }
                let multiFile = picksSubtitleSource
                    || !subtitleLangs.isEmpty || !autoSubtitleLangs.isEmpty
                let request = DownloadRequest(
                    url: info.sourceURL,
                    videoID: info.videoID,
                    formatID: formatID,
                    subtitleLangs: subtitleLangs,
                    autoSubtitleLangs: autoSubtitleLangs,
                    subtitleTracks: subtitleTracks,
                    primarySubtitleTrackID: primarySubtitleTrackID,
                    preferredSubtitleLanguageCode: primarySubtitleTrackID.map(normalizedLang),
                    sourceLanguageIntent: readySourceLanguageIntent,
                    subtitleSourcePolicy: sourcePolicy,
                    destinationDirectory: Self.destinationDirectory(
                        forTitle: info.title, multiFile: multiFile, root: saveLocation.folder
                    ),
                    preferredTitle: (candidate.kind == .pageMain || candidate.kind == .directFile)
                        ? info.title : nil,
                    outputFormat: queuedConfiguration.outputFormat
                )
                let queueID = queue.enqueue(
                    info: info,
                    request: request,
                    chineseMode: mode,
                    settings: currentSettings,
                    libraryItemID: libraryItemID,
                    libraryVersionID: libraryVersionID,
                    startImmediately: true,
                    submittedLink: urlString
                )
                // 队列因识别能力缺失拒绝启动时，条目会停在「待开始」：把它说出来，而不是什么都不发生。
                if let queued = queue.items.first(where: { $0.id == queueID }), queued.isDeferredDraft {
                    result.issues.append(Self.blockedStartIssue(for: queued, urlString: urlString))
                } else {
                    result.startedCount += 1
                }
            } catch is CancellationError {
                abandonBatchIfCurrent(token)
                return nil
            } catch {
                guard token == session else { return nil }
                if case MoongateError.cancelled = error {
                    abandonBatchIfCurrent(token)
                    return nil
                }
                // 每条链接保留自己的失败原因与修复方式，不再只剩一个域名。
                result.issues.append(
                    Self.newDownloadIssue(for: error, urlString: urlString, title: knownTitle)
                )
            }
        }
        guard token == session else { return nil }
        batchStatusText = nil
        newDownloadProgress = nil
        stage = .idle
        let addedCount = result.startedCount + result.issues.filter { !$0.keepsLink }.count
        if let translationSetupReason, addedCount > 0 {
            result.issues.append(
                NewDownloadIssue(
                    url: "",
                    host: "",
                    reason: CoreL10n.t(L.Download.noticeTranslationNotReady, translationSetupReason),
                    recovery: .translationSettings,
                    keepsLink: false
                )
            )
        }
        if let notice = saveLocation.notice, addedCount > 0 {
            result.issues.append(
                NewDownloadIssue(url: "", host: "", reason: notice, recovery: .none, keepsLink: false)
            )
        }
        enqueueNotice = Self.batchSummary(for: result)
        return result
    }

    /// 这一轮解析被打断、又没有新的解析接手时，把界面状态还原，
    /// 否则会一直停在「解析中」，之后的新建下载都会被当成正忙。
    private func abandonBatchIfCurrent(_ token: Int) {
        guard token == session, case .resolving = stage else { return }
        session += 1
        batchStatusText = nil
        newDownloadProgress = nil
        stage = .idle
    }

    func cancelParse() {
        switch stage {
        case .resolving:
            session += 1
            parseTask?.cancel()
            parseTask = nil
            batchStatusText = nil
            newDownloadProgress = nil
            stage = .idle
        case .idle:
            break
        }
    }

    /// Creates a distinct QueueItem for a completed library version. Each
    /// reprocess gets an isolated output folder, and only a source-quality
    /// refresh is allowed to call the network engine again.
    @discardableResult
    func enqueueLibraryReprocess(
        item: MoongateCore.LibraryItem,
        configuration: LibraryProcessingConfiguration,
        plan: ReprocessPlan
    ) async throws -> UUID {
        guard let sourceVersion = item.latestVersion else {
            throw MoongateError.analyzeFailed(CoreL10n.t(L.Download.reprocessVersionMissing))
        }
        // A recorded model the person left as it was, that this Mac cannot run (deleted,
        // a placeholder, a cloud model's name): recognize with the current model instead
        // of leaving the task waiting for a file that is gone. A model the person picked
        // is kept as it is, even when it is not installed.
        var configuration = configuration
        configuration.transcriptionModel = QueuedProcessingConfiguration.reprocessTranscriptionModel(
            chosen: configuration.transcriptionModel,
            recorded: sourceVersion.processing.configuration.transcriptionModel,
            settings: settings
        )
        let refreshesSourceVideo = plan.steps.contains(.refreshVideo)
        let sourceURL: String
        if refreshesSourceVideo {
            guard let source = item.source, source.supportsRestart else {
                throw MoongateError.analyzeFailed(CoreL10n.t(L.Download.reprocessNeedsSourceDownload))
            }
            sourceURL = source.urlString
        } else {
            // QueueManager skips the network for local reprocesses. A
            // non-HTTP scheme keeps recovered records source-less when their
            // snapshot is persisted instead of inventing a fake web link.
            sourceURL = item.source?.urlString ?? "moongate-library://\(item.id.uuidString)"
        }

        hydrateCredentials()
        // An export is made from this version, never an input to the next one.
        let existingArtifacts = sourceVersion.artifacts.compactMap { artifact -> (LibraryArtifact, URL)? in
            guard artifact.role != .export else { return nil }
            // The source version's own folder: it may be a download folder chosen earlier.
            let root = sourceVersion.root(default: Self.appDownloadsDirectory).standardizedFileURL
            let candidate = root.appendingPathComponent(artifact.relativePath).standardizedFileURL
            let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            guard candidate.path.hasPrefix(rootPrefix),
                  FileManager.default.fileExists(atPath: candidate.path) else {
                return nil
            }
            return (artifact, candidate)
        }
        let existingFiles = existingArtifacts.map(\.1)
        guard existingFiles.contains(where: { QueueManager.videoExtensions.contains($0.pathExtension.lowercased()) }) else {
            throw Self.sourceVideoMissing()
        }

        let outputFormat: OutputFormat
        if let rawOutputFormat = configuration.outputFormat?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOutputFormat.isEmpty {
            guard let parsed = OutputFormat(rawValue: rawOutputFormat) else {
                throw MoongateError.analyzeFailed(CoreL10n.t(L.Download.reprocessInvalidOutputFormat))
            }
            outputFormat = parsed
        } else {
            outputFormat = .original
        }
        let needsBurn = plan.steps.contains(.burn)
        let needsTranslation = plan.steps.contains(.translate)
        let requiresASR = plan.steps.contains(.transcribe)
        let subtitleSourceChanged = sourceVersion.processing.configuration.subtitleSource != configuration.subtitleSource
        let reusesCompletedSubtitle = needsBurn && !needsTranslation && !requiresASR && !subtitleSourceChanged
        let configuredSubtitleKind: SubtitleSourceKind?
        if let rawSubtitleSource = configuration.subtitleSource?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSubtitleSource.isEmpty {
            guard let parsed = SubtitleSourceKind(rawValue: rawSubtitleSource) else {
                throw MoongateError.analyzeFailed(CoreL10n.t(L.Download.reprocessInvalidSubtitleSource))
            }
            configuredSubtitleKind = parsed
        } else {
            configuredSubtitleKind = nil
        }
        let mode: ChineseSubtitleMode
        if let configuredMode = ChineseSubtitleMode(rawValue: configuration.subtitleMode ?? "") {
            mode = configuredMode
        } else if needsBurn {
            mode = needsTranslation ? .burnIn : .burnOriginal
        } else if needsTranslation {
            mode = .srtOnly
        } else {
            mode = .off
        }
        let requiresSubtitleInput = mode != .off
            && (needsBurn || needsTranslation || requiresASR || subtitleSourceChanged)
        guard dependenciesReady(for: mode) else {
            throw MoongateError.analyzeFailed(CoreL10n.t(L.Download.reprocessDependenciesNeeded))
        }

        var taskSettings = settings
        if let rawStyle = configuration.subtitleStyle,
           let style = SubtitleStyle(rawValue: rawStyle) {
            taskSettings.subtitleStyle = style
        }
        if let targetLanguage = configuration.targetLanguage,
           !targetLanguage.isEmpty {
            taskSettings.translationTargetLanguage = targetLanguage
        }
        if let translationModel = configuration.translationModel,
           !translationModel.isEmpty {
            if taskSettings.translationFollowsDefault {
                taskSettings.aiModel = translationModel
            } else {
                taskSettings.translationModel = translationModel
            }
        }
        // Reuse the queued-draft model resolver instead of changing only the
        // visible model ID. A different local model must also resolve to its
        // verified managed path; otherwise an unavailable selection would
        // silently run the previous model file. Keep the other task-scoped
        // settings unchanged while applying this focused ASR override.
        let taskConfiguration = QueuedProcessingConfiguration(
            targetLanguage: taskSettings.translationTargetLanguage,
            transcriptionModel: requiresASR ? configuration.transcriptionModel : nil,
            subtitleStyle: taskSettings.subtitleStyle
        )
        taskSettings = taskConfiguration.applying(to: taskSettings)
        // "Translate again without lyrics", or a version made that way: no lyrics, whatever
        // the setting says. A recorded "lrclib:" is only where earlier lyrics came from.
        let declinesLyricsReference = configuration.declinesLyricsReference
        if declinesLyricsReference { taskSettings.lyricsReferenceEnabled = false }
        guard let sourceVideo = existingArtifacts.first(where: {
            QueueManager.videoExtensions.contains($0.1.pathExtension.lowercased())
        })?.1 else {
            throw Self.sourceVideoMissing()
        }
        let versionDirectory = try ReprocessWorkspace.createVersionDirectory(
            beside: sourceVideo.deletingLastPathComponent(),
            versionNumber: sourceVersion.number + 1
        )
        // A source-quality refresh downloads a new video into vN. Keep only
        // reusable subtitles there; copying v1's video would create an
        // unindexed duplicate once the fresh download completes.
        // Recognizing again starts without the earlier recognized subtitles: the pipeline
        // reuses any it finds, and the new model's result would never be made.
        let artifactURLsByID = Dictionary(uniqueKeysWithValues: existingArtifacts.map { ($0.0.id, $0.1) })
        let artifactsToCopy: [URL]
        if refreshesSourceVideo {
            artifactsToCopy = existingArtifacts.compactMap { artifact, url in
                if requiresASR, ReprocessWorkspace.isRecognitionOutput(artifact) { return nil }
                switch artifact.role {
                case .video, .renderedVideo, .export: return nil
                case .sourceSubtitle, .translatedSubtitle, .subtitleDocument, .screenText, .thumbnail, .other: return url
                }
            }
        } else {
            artifactsToCopy = ReprocessWorkspace.localReprocessArtifacts(
                from: sourceVersion,
                requiresCleanVideo: needsBurn,
                dropsRecognizedSubtitles: requiresASR
            ).compactMap { artifactURLsByID[$0.id] }
        }
        let isolatedFiles = try ReprocessWorkspace.copyArtifacts(artifactsToCopy, to: versionDirectory)
        if !refreshesSourceVideo,
           !isolatedFiles.contains(where: { QueueManager.videoExtensions.contains($0.pathExtension.lowercased()) }) {
            throw MoongateError.analyzeFailed(CoreL10n.t(L.Download.reprocessCannotPrepareVersion))
        }

        let subtitleFiles = isolatedFiles.filter {
            ["srt", "vtt"].contains($0.pathExtension.lowercased())
        }
        let translatedSubtitle = subtitleFiles.first {
            TranslationLanguage.isTranslatedSubtitleFileName($0.lastPathComponent)
        }
        let untranslatedSubtitles = subtitleFiles.filter {
            !TranslationLanguage.isTranslatedSubtitleFileName($0.lastPathComponent)
        }
        // A version that used the video's own target-language subtitle keeps that file
        // beside the source one; a translation must start from the source.
        let existingSourceSubtitle = (needsTranslation
            ? untranslatedSubtitles.first { !Self.subtitleFile($0, isIn: taskSettings.translationTargetLanguage) }
            : nil) ?? untranslatedSubtitles.first

        let subtitleKind: SubtitleSourceKind?
        let selectedSubtitle: URL?
        if reusesCompletedSubtitle {
            guard let reusableSubtitle = translatedSubtitle ?? existingSourceSubtitle else {
                throw MoongateError.analyzeFailed(CoreL10n.t(L.Download.reprocessNoReusableSubtitle))
            }
            subtitleKind = .importedFile
            selectedSubtitle = reusableSubtitle
        } else if requiresASR {
            subtitleKind = configuredSubtitleKind == .cloudASR ? .cloudASR : .localASR
            selectedSubtitle = nil
        } else if requiresSubtitleInput {
            // "Automatic" carries no explicit source. Resolve it to something
            // the pipeline can run: reuse the subtitles this item already has,
            // otherwise recognize them on this Mac.
            let resolvedSubtitleKind: SubtitleSourceKind = configuredSubtitleKind
                ?? (existingSourceSubtitle != nil ? .importedFile : .localASR)
            switch resolvedSubtitleKind {
            case .localASR, .cloudASR:
                // The planner normally reaches this through `requiresASR`.
                // Keep the choice explicit if a migrated record gets here.
                subtitleKind = resolvedSubtitleKind
                selectedSubtitle = nil
            case .manual, .platformAuto, .hlsManifest, .importedFile:
                guard let existingSourceSubtitle else {
                    throw MoongateError.analyzeFailed(CoreL10n.t(L.Download.reprocessNoSourceSubtitle))
                }
                // 0.9 can select a known existing subtitle but cannot invent
                // a new remote/manual track without a picker. Normalise it to
                // importedFile and pass the exact isolated path below.
                subtitleKind = .importedFile
                selectedSubtitle = existingSourceSubtitle
            }
        } else {
            subtitleKind = nil
            selectedSubtitle = nil
        }
        // Local ASR is resolved from the immutable per-task snapshot in
        // QueueManager. Do not preflight the mutable global generator here:
        // it can still point to the previous model and would either reject a
        // valid replacement or let an unavailable one inherit that old file.
        // QueueManager leaves an unavailable selection queued with a
        // recoverable preparation message instead.
        if subtitleKind == .cloudASR, !queue.hasCloudASRGenerator {
            openCloudASRSettings()
            throw MoongateError.analyzeFailed(CoreL10n.t(L.Download.reprocessCloudRecognitionNotConfigured))
        }

        let subtitleTrack = subtitleKind.map { kind in
            ReprocessWorkspace.subtitleTrack(
                kind: kind,
                file: selectedSubtitle,
                // A finished translation that is only burned again must not be translated again.
                finishedTranslationLanguage: selectedSubtitle != nil && selectedSubtitle == translatedSubtitle
                    ? taskSettings.translationTargetLanguage
                    : nil
            )
        }
        let sourcePolicy: SubtitleSourcePolicy
        switch subtitleKind {
        case .localASR: sourcePolicy = .forceLocalASR
        case .cloudASR: sourcePolicy = .cloudASR
        case .importedFile: sourcePolicy = .importedFile
        case .manual, .platformAuto, .hlsManifest, .none: sourcePolicy = .autoBest
        }

        let formatID = configuration.quality?.isEmpty == false ? configuration.quality! : "best"
        let request = DownloadRequest(
            url: sourceURL,
            videoID: "library-\(item.id.uuidString)",
            formatID: formatID,
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: subtitleTrack.map { [$0] } ?? [],
            primarySubtitleTrackID: subtitleTrack?.id,
            preferredSubtitleLanguageCode: subtitleTrack?.languageCode,
            sourceLanguageIntent: .automatic,
            subtitleSourcePolicy: sourcePolicy,
            importedSubtitleFileURL: selectedSubtitle,
            destinationDirectory: versionDirectory,
            preferredTitle: item.title,
            outputFormat: outputFormat
        )
        let info = VideoInfo(
            sourceURL: sourceURL,
            videoID: "library-\(item.id.uuidString)",
            title: item.title,
            durationText: nil,
            thumbnailURL: item.thumbnail.flatMap { URL(string: $0.urlString) },
            uploader: nil,
            formats: [FormatChoice(id: formatID, label: CoreL10n.t(L.Download.reprocessFormatLabel))],
            subtitles: subtitleTrack.map { [$0] } ?? []
        )
        let reuseExistingArtifacts = !refreshesSourceVideo
        let taskID = queue.enqueueReprocess(
            info: info,
            request: request,
            chineseMode: mode,
            settings: taskSettings,
            existingFiles: isolatedFiles,
            libraryItemID: item.id,
            libraryVersionID: plan.outputVersionID,
            reuseExistingArtifacts: reuseExistingArtifacts,
            // The new version reuses the same video only when it does not refresh it.
            playbackConversionKeptOriginal: reuseExistingArtifacts
                && sourceVersion.playbackConversionKeptOriginal == true,
            // Without recognizing again, the subtitle is the one the earlier model made.
            inheritedTranscriptionModel: requiresASR ? nil : sourceVersion.processing.configuration.transcriptionModel,
            declinesLyricsReference: declinesLyricsReference
        )
        enqueueNotice = CoreL10n.t(L.Download.reprocessTaskCreated, item.title)
        return taskID
    }

    /// Whether a subtitle named `….<lang>.srt` is in this language (same script for Chinese).
    nonisolated static func subtitleFile(_ file: URL, isIn language: String) -> Bool {
        let stem = file.deletingPathExtension().lastPathComponent
        guard let dot = stem.lastIndex(of: ".") else { return false }
        let code = String(stem[stem.index(after: dot)...])
        return TranslationLanguage.matches(source: code, target: language)
    }

    /// 字幕 id 归一成语言代码：小写、取首个 `-` 前的部分。
    /// 这样上次选「ja」能匹配下个视频的「ja」/「ja-JP」/「ja-orig」/自动生成的日语字幕。
    private func normalizedLang(_ id: String) -> String {
        SubtitleLanguageChoice.normalizedLanguageCode(SubtitleTrackID(rawValue: id).languageCode)
    }

    func availableSubtitleChoices(for info: VideoInfo) -> [SubtitleChoice] {
        var choices = info.subtitles

        var seenIDs = Set(choices.map(\.id))
        let preferredSourceLanguage = effectiveSourceLanguagePreference(for: info)
        if info.subtitles.isEmpty {
            appendLocalASRChoice(
                languageCode: preferredSourceLanguage,
                label: preferredSourceLanguage == "auto" ? CoreL10n.t(L.Ready.localASRAutoDetectLabel) : nil,
                to: &choices,
                seenIDs: &seenIDs
            )
            return choices
        }

        var seenLanguages: Set<String> = []
        for subtitle in info.subtitles {
            let languageCode = normalizedLang(subtitle.languageCode)
            guard !languageCode.isEmpty, seenLanguages.insert(languageCode).inserted else { continue }

            appendLocalASRChoice(
                languageCode: languageCode,
                label: subtitle.label,
                to: &choices,
                seenIDs: &seenIDs
            )
        }
        if preferredSourceLanguage != "auto" {
            appendLocalASRChoice(
                languageCode: preferredSourceLanguage,
                label: TranslationLanguage.sourceDisplayName(for: preferredSourceLanguage),
                to: &choices,
                seenIDs: &seenIDs
            )
        }
        return choices
    }

    private func appendLocalASRChoice(
        languageCode: String,
        label: String?,
        to choices: inout [SubtitleChoice],
        seenIDs: inout Set<String>
    ) {
        let localASR = SubtitleChoice(
            languageCode: languageCode,
            label: TranslationLanguage.sourceDisplayName(for: languageCode)
                ?? label
                ?? CoreL10n.t(L.Ready.localASRAutoDetectLabel),
            sourceKind: .localASR,
            provider: "whisper.cpp",
            variant: "local"
        )
        if seenIDs.insert(localASR.id).inserted {
            choices.append(localASR)
        }
    }

    func effectiveSourceLanguagePreference(for info: VideoInfo) -> String {
        let preferred = readySourceLanguagePreference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto"
            ? "auto"
            : LanguageCatalog.normalize(readySourceLanguagePreference)
        if preferred != "auto" {
            return preferred
        }
        if let detectedLanguageCode = info.detectedLanguageCode,
           !detectedLanguageCode.isEmpty {
            return detectedLanguageCode
        }
        return SubtitleLanguageRecommender.inferredLocalASRLanguageCode(title: info.title) ?? "auto"
    }

    /// The subtitle tracks a new task downloads: the chosen source, and the video's own
    /// subtitle in the target language when there is one and the setting keeps it.
    nonisolated static func plannedSubtitleTracks(
        source: SubtitleChoice,
        choices: [SubtitleChoice],
        mode: ChineseSubtitleMode,
        settings: AppSettings
    ) -> PlatformTargetSubtitle.RequestedTracks {
        PlatformTargetSubtitle.requestedTracks(
            source: source,
            choices: choices,
            targetLanguageCode: settings.translationTargetLanguage,
            mode: mode,
            preference: settings.platformTargetSubtitleChoice
        )
    }

    func subtitleSourceDecision(
        for info: VideoInfo,
        targetLanguage: String? = nil,
        sourcePolicy: SubtitleSourcePolicy,
        preferredSourceLanguageCode: String? = nil
    ) -> SubtitleSourceDecisionReport {
        SubtitleSourceDecision.decide(
            videoTitle: info.title,
            detectedLanguageCode: info.detectedLanguageCode,
            targetLanguageCode: targetLanguage ?? settings.translationTargetLanguage,
            preferredSourceLanguageCode: preferredSourceLanguageCode ?? readySourceLanguagePreference,
            sourcePolicy: sourcePolicy,
            choices: availableSubtitleChoices(for: info),
            localASRAvailable: localASRReadyForDownload,
            cloudASRAvailable: queue.hasCloudASRGenerator
        )
    }

    var localASRReadyForDownload: Bool {
        queue.hasLocalASRGenerator
    }

    // MARK: - 原声语言

    static let sourceLanguagePreferenceOptions: [SourceLanguagePreferenceOption] = [
        SourceLanguagePreferenceOption(code: "auto"),
        SourceLanguagePreferenceOption(code: "en"),
        SourceLanguagePreferenceOption(code: "ja"),
        SourceLanguagePreferenceOption(code: "zh-Hans"),
        SourceLanguagePreferenceOption(code: "ko"),
        SourceLanguagePreferenceOption(code: "yue"),
    ]

    static func sourceLanguageIntent(from preference: String) -> SourceLanguageIntent {
        let normalized = preference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto"
            ? "auto"
            : LanguageCatalog.normalize(preference)
        return normalized == "auto" ? .automatic : .language(normalized)
    }

    static func sourceLanguagePreference(from intent: SourceLanguageIntent) -> String {
        switch intent {
        case .automatic:
            return "auto"
        case .language(let code):
            return LanguageCatalog.normalize(code)
        }
    }

    func openSettings(paneID: String? = nil) {
        pendingSettingsPaneID = paneID
        showSettings = true
        settingsWindowRequest &+= 1
    }

    func openLocalASRSettings() {
        settingsNotice = nil
        localRecognitionCapabilitySetupRequest = .defaults
        openSettings(paneID: "subtitlesLanguage")
    }

    /// From a task the sheet opens on the main window (`LocalRecognitionTaskSetupSheet`); the
    /// name stays because every recovery entry point calls it.
    func openLocalASRSettings(forQueuedTaskID queueID: UUID) {
        localRecognitionTaskSetupID = queueID
    }

    /// Keeps the ready-page recovery entry point stable while the queued-task
    /// variant below carries task context for a draft-specific repair.
    func openCloudASRSettings() {
        openCloudASRSettings(forQueuedTaskID: nil)
    }

    func openCloudASRSettings(forQueuedTaskID queueID: UUID?) {
        // 为什么带到这里，由「云端识别」那一段自己说（L.Settings.cloudASRSetupHint）。
        cloudRecognitionConfigurationRequestQueueID = queueID
        cloudRecognitionConfigurationRequested = true
        openSettings(paneID: "servicesAccounts")
    }

    private func shouldRequireTranslationReadiness(
        for mode: ChineseSubtitleMode,
        info: VideoInfo,
        subtitleLangs: [String],
        autoSubtitleLangs: [String]
    ) -> Bool {
        mode.requiresTranslation
            && !translationSourceMatchesTarget(
                in: info,
                subtitleLangs: subtitleLangs,
                autoSubtitleLangs: autoSubtitleLangs
            )
    }

    private func translationSourceMatchesTarget(
        in info: VideoInfo,
        subtitleLangs: [String],
        autoSubtitleLangs: [String]
    ) -> Bool {
        let sourceID = subtitleLangs.first ?? autoSubtitleLangs.first
        guard let sourceID else { return false }
        guard info.subtitles.contains(where: { $0.languageCode == sourceID }) else { return false }
        return TranslationLanguage.matches(source: sourceID, target: settings.translationTargetLanguage)
    }

    /// 嵌入字幕需要的视频处理组件是否缺失。只做判断，不弹任何窗口。
    private func burnerComponentMissing(for mode: ChineseSubtitleMode) -> Bool {
        guard mode.requiresBurner else { return false }
        return DependencySetup.missing.contains(where: { $0.id == "ffmpeg" })
    }

    private func dependenciesReady(for mode: ChineseSubtitleMode) -> Bool {
        guard burnerComponentMissing(for: mode) else { return true }
        dependencySetupIsForBurning = true
        showDependencySetup = true
        return false
    }

    func translationReadinessForCurrentSettings() -> TranslationReadiness {
        translationReadinessForCurrentSettings(context: currentTranslationContext())
    }

    private func translationReadinessForCurrentSettings(context: TranslationContext) -> TranslationReadiness {
        if runtimeTranslationReadinessContext == context,
           let runtimeTranslationReadiness {
            return runtimeTranslationReadiness
        }
        return settings.translationReadiness(context: context)
    }

    func translationReadinessMessageForCurrentSettings() -> String {
        translationReadinessMessageForCurrentSettings(context: currentTranslationContext())
    }

    private func translationReadinessMessageForCurrentSettings(context: TranslationContext) -> String {
        let readiness = translationReadinessForCurrentSettings(context: context)
        return translationReadinessMessage(for: readiness)
    }

    private func translationReadinessMessage(for readiness: TranslationReadiness) -> String {
        guard !readiness.isReady else { return CoreL10n.t(L.Settings.statusReady) }
        let message = readiness.issues.map(\.message).joined(separator: " ")
        return message.isEmpty ? CoreL10n.t(L.Settings.readinessUnavailable) : message
    }

    /// 新建下载用：只回答「翻译为什么还不能用」，不打开设置、不拦截下载。nil 表示可用。
    private func translationNotReadyReason(
        for mode: ChineseSubtitleMode,
        settings: AppSettings,
        context: TranslationContext
    ) async -> String? {
        guard mode.requiresTranslation else { return nil }
        let readiness = await settings.translationRuntimeReadiness(
            context: context,
            evaluator: runtimeReadinessEvaluator
        )
        return readiness.isReady ? nil : translationReadinessMessage(for: readiness)
    }

    func refreshTranslationRuntimeReadiness() {
        runtimeReadinessTask?.cancel()
        let settings = settings
        let context = currentTranslationContext()
        runtimeTranslationReadinessContext = context
        runtimeTranslationReadiness = settings.translationReadiness(context: context)
        runtimeReadinessTask = Task { [runtimeReadinessEvaluator] in
            let readiness = await settings.translationRuntimeReadiness(
                context: context,
                evaluator: runtimeReadinessEvaluator
            )
            guard !Task.isCancelled else { return }
            guard self.runtimeTranslationReadinessContext == context else { return }
            self.runtimeTranslationReadiness = readiness
        }
    }

    private func currentTranslationContext() -> TranslationContext {
        settings.makeTranslationContext(sourceLanguage: nil)
    }

    /// Adopts a runtime that is already installed locally. This is intentionally
    /// not an installer: without a published, verified project asset the app
    /// must not pretend it can download or repair the runtime.
    @discardableResult
    func adoptExistingLocalASRRuntime() -> Bool {
        // This action writes settings. The launch-time value deliberately
        // omits Keychain credentials, so hydrate before copying it into a
        // draft or save() would interpret empty tokens as removals.
        hydrateCredentials()
        // The places and their order (app folder, saved path, bundle, Homebrew, PATH)
        // are the locator's. Homebrew is in that list outright: Finder-launched apps
        // often receive a minimal PATH.
        guard let runtime = ComponentLocator.standard.locateLocalRecognitionRuntime(
            runtimeDirectory: ComponentLocator.defaultLocalRecognitionRuntimeDirectory,
            configuredPath: settings.localASRRuntimePath,
            bundledRuntimeDirectory: Bundle.main.resourceURL?
                .appendingPathComponent("asr", isDirectory: true)
                .appendingPathComponent("runtime", isDirectory: true)
        ) else {
            settingsNotice = nil
            return false
        }

        var draft = settings
        draft.localASRRuntimePath = runtime.executableURL.path
        do {
            try draft.save()
            settings = draft
            settingsNotice = nil
            return true
        } catch {
            reportSettingsSaveFailure(error)
            return false
        }
    }

    // MARK: - 启动：欢迎页退役

    /// The welcome page is retired: downloads start from the first paste. The flag is still
    /// read and written because Windows shares the settings file. Returns the settings to
    /// write, or nil when there is nothing to do. Settings loaded at launch carry no
    /// credentials; ones still holding legacy plaintext tokens are left for the regular
    /// credential migration instead of being rewritten here.
    static func markingWelcomeCompleted(_ settings: AppSettings) -> AppSettings? {
        guard !settings.onboardingCompleted else { return nil }
        let hasPlaintextTokens = !settings.translationAuthToken.isEmpty
            || !settings.aiAuthToken.isEmpty
            || !settings.summaryAuthToken.isEmpty
            || !settings.cloudASRAuthToken.isEmpty
        guard !hasPlaintextTokens else { return nil }
        var draft = settings
        draft.onboardingCompleted = true
        return draft
    }

    func markWelcomeCompletedIfNeeded() {
        guard let draft = Self.markingWelcomeCompleted(settings) else { return }
        do {
            try persistLaunchSettings(draft)
            settings.onboardingCompleted = true
        } catch {
            // Not worth a message: nothing reads the flag on this Mac any more.
        }
    }

    // MARK: - 下载组件

    /// Loads the component statuses and schedules the silent daily freshness check, which
    /// waits until no task is running. Never blocks launch.
    private func startComponentMaintenance() {
        guard components.isEnabled else { return }
        Task { await components.refreshStatuses() }
        components.scheduleDailyCheck { [weak self] in
            self?.hasRunningWork == false
        }
    }

    /// True while a link is read or any task has started and not finished (paused included;
    /// drafts that were never started are not work).
    var hasRunningWork: Bool {
        isParsing || queue.items.contains { item in
            switch item.stage {
            case .downloading, .translating, .burning, .cancelling: return true
            case .queued: return !item.isDeferredDraft
            case .done, .failed, .cancelled: return false
            }
        }
    }

    /// The fix action of a failed library task whose problem is a download component. yt-dlp
    /// and deno: the task is retried and updates the components first. ffmpeg: the existing
    /// Homebrew sheet.
    func repairComponents(forQueueItem id: UUID) {
        if let repair = queue.componentRepair(for: id), repair.isAutomatic,
           queue.retryRepairingComponents(id, repair: repair) {
            return
        }
        showDependencySetup = true
    }

    /// The same fix for a saved record whose task is gone (after a restart). There is no
    /// queue task to retry, so yt-dlp and deno are updated here and `retry` then runs once,
    /// also when they were already the latest (the app may have updated them since). A repair
    /// the app cannot do itself, or one that failed, opens the component sheet instead.
    /// Returns whether `retry` ran.
    @discardableResult
    func repairComponents(
        after failure: MoongateCore.Failure?,
        thenRetry retry: @MainActor () -> Void
    ) async -> Bool {
        let components = components
        guard components.isEnabled,
              let failure,
              let repair = DownloadComponentRepair.repair(
                  for: failure, ffmpegMissing: { components.isMergingFFmpegMissing() }
              ),
              repair.isAutomatic else {
            showDependencySetup = true
            return false
        }
        switch await components.repairOutcome(repair) {
        case .changed, .unchanged:
            retry()
            return true
        case .failed:
            showDependencySetup = true
            return false
        case .cancelled:
            return false
        }
    }

    // MARK: - 设置与站点登录

    /// 保存设置；失败时设置窗口底部说一句「没能保存」，系统给的原因只进诊断日志。
    @discardableResult
    func saveSettings() -> Bool {
        do {
            try settings.save()
            settingsNotice = nil
            return true
        } catch {
            reportSettingsSaveFailure(error)
            return false
        }
    }

    /// Persist the editor's candidate before publishing it. The live setter
    /// applies it to the queues and services, so an unsuccessful write must
    /// not update the model or make the next explicit retry look like a no-op.
    @discardableResult
    func saveSettingsDraft(_ candidate: AppSettings) -> Bool {
        var recovery = settingsDraftRecovery
        let outcome = recovery.save(candidate, current: settings) { try $0.save() }
        if recovery != settingsDraftRecovery { settingsDraftRecovery = recovery }
        switch outcome {
        case .success(nil):
            return true
        case .success(let saved?):
            if saved != settings { settings = saved }
            settingsNotice = nil
            return true
        case .failure(let error):
            reportSettingsSaveFailure(error)
            return false
        }
    }

    func discardFailedSettingsDraft() {
        guard settingsDraftRecovery.hasFailure else { return }
        settingsDraftRecovery.discard()
        settingsNotice = nil
    }

    func reportSettingsSaveFailure(_ error: Error) {
        DiagnosticLog.shared.error("settings save failed: \(error.localizedDescription)", category: "settings")
        settingsNotice = CoreL10n.t(L.Settings.saveFailed)
    }

    /// 设置窗里点「登录 ××」：先保存设置再收起设置窗。保存失败则保持设置窗打开、不进入登录
    /// （settingsNotice 已写明原因），避免静默丢掉用户刚改的草稿（SETTINGS-001）。
    func requestLogin(site: String) {
        guard saveSettings() else { return }
        pendingLoginSite = site
        showSettings = false
    }

    /// 设置窗里点「配置依赖」：先保存设置再收起设置窗。保存失败则保持设置窗打开、不进入依赖流程。
    /// 与 requestLogin 一致先 save：设置窗 onDisappear 会用磁盘值回滚 model.settings，
    /// 不先落盘就会丢掉用户在设置里改了但还没点「完成」的草稿。
    func requestDependencySetup() {
        guard saveSettings() else { return }
        pendingDependencySetup = true
        showSettings = false
    }

    /// 设置 sheet 的 onDismiss 调用：若有待弹出的二级流程则继续弹出。
    func consumePendingSettingsActions() {
        consumePendingLogin()
        consumePendingDependencySetup()
    }

    private func consumePendingLogin() {
        guard let site = pendingLoginSite else { return }
        pendingLoginSite = nil
        loginStartURL = nil
        loginSite = CookieSites.loginSiteIdentifier(site: site, failedURL: nil)
    }

    private func consumePendingDependencySetup() {
        guard pendingDependencySetup else { return }
        pendingDependencySetup = false
        showDependencySetup = true
    }

    func closeDependencySetup() {
        showDependencySetup = false
        // The sheet was the answer to why it opened; closing it answers that too.
        // A failed save is another matter and stays.
        dependencySetupIsForBurning = false
    }

    func completeDependencySetup() {
        showDependencySetup = false
        dependencySetupIsForBurning = false
    }

    /// 队列中某个登录类失败项点「登录」：打开对应站点登录窗，登录成功后自动重试该站点全部失败项。
    func openLoginForQueueItem(site: String, loginURL: URL?) {
        pendingQueueLoginSite = site
        loginStartURL = loginURL
        loginSite = CookieSites.loginSiteIdentifier(site: site, failedURL: loginURL)
    }

    /// 登录窗导出 cookies 成功后调用：关窗并自动重试所有在等这次登录的操作。
    func loginCompleted() {
        let completedSite = loginSite
        loginSite = nil
        loginStartURL = nil
        // 队列登录类失败：重试该站点全部失败项（下载阶段的登录失败走这条路）。
        // 先按队列项自己记录的站点标识重试，再按规范站点标识重试一次（已重试的不再是失败项，不会重复）。
        // 不论登录窗是从哪里打开的（队列、失败页、设置），在等这个站点登录的队列项都一并重试。
        var retriedSites: [String] = []
        for site in [pendingQueueLoginSite, completedSite].compactMap({ $0 }) {
            if retriedSites.contains(where: { $0.caseInsensitiveCompare(site) == .orderedSame }) { continue }
            retriedSites.append(site)
            queue.retryFailedNeedingLogin(site: site)
        }
        pendingQueueLoginSite = nil
    }

    func cancelLogin() {
        loginSite = nil
        loginStartURL = nil
        pendingQueueLoginSite = nil
    }
}
