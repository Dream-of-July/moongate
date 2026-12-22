import AppKit
import Combine
import Foundation
import UserNotifications
#if canImport(MoongateCore)
import MoongateCore
#endif

// `QueueCompletionNotification` and `QueueCompletionNotifying` live in MoongateCore
// (Pipeline/QueueCompletionNotification.swift).

@MainActor
final class SystemQueueCompletionNotifier: QueueCompletionNotifying {
    private let settingsProvider: () -> AppSettings
    private let resultIsOnScreen: @MainActor () -> Bool
    private let post: @MainActor (UNNotificationRequest) async -> Bool
    private let playSound: @MainActor () -> Void
    private let canPost: @MainActor () async -> Bool
    private let coverFile: @MainActor (URL) async -> URL?

    /// - Parameters:
    ///   - post: 发出通知，返回系统是否收下。
    ///   - canPost: 用户是否允许通知；不允许时不必去取封面。
    ///   - coverFile: 把封面存成通知能用的临时图片；取不到时返回 nil。
    init(
        settingsProvider: @escaping () -> AppSettings,
        resultIsOnScreen: @escaping @MainActor () -> Bool = { SystemQueueCompletionNotifier.resultIsOnScreen() },
        post: @escaping @MainActor (UNNotificationRequest) async -> Bool = SystemQueueCompletionNotifier.postToSystem,
        playSound: @escaping @MainActor () -> Void = { NSSound.beep() },
        canPost: @escaping @MainActor () async -> Bool = SystemQueueCompletionNotifier.systemAllowsPosting,
        coverFile: @escaping @MainActor (URL) async -> URL? = { await NotificationCover.file(for: $0) }
    ) {
        self.settingsProvider = settingsProvider
        self.resultIsOnScreen = resultIsOnScreen
        self.post = post
        self.playSound = playSound
        self.canPost = canPost
        self.coverFile = coverFile
    }

    /// App 在前台、主窗口也在屏幕上时，用户直接看得到结果，不用再发通知。
    /// 关窗只是隐藏，App 仍是前台，所以只看 isActive 不够。
    static func resultIsOnScreen() -> Bool {
        NSApplication.shared.isActive && MainWindowPresenter.shared.isOnScreen
    }

    /// 没有 bundle id 的环境（`swift run`、单元测试）里取通知中心会直接崩溃。
    private static func systemAllowsPosting() async -> Bool {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        return allowsPosting(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
    }

    private static func postToSystem(_ request: UNNotificationRequest) async -> Bool {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            DiagnosticLog.shared.error("completion notification could not be posted: \(error.localizedDescription)", category: "notifications")
            return false
        }
    }

    static func allowsPosting(_ status: UNAuthorizationStatus) -> Bool {
        status == .authorized || status == .provisional
    }

    func queueDidComplete(_ notification: QueueCompletionNotification) {
        let settings = settingsProvider()
        guard settings.completionNotificationsEnabled || settings.completionSoundEnabled else { return }

        if settings.completionNotificationsEnabled, !resultIsOnScreen() {
            let content = UNMutableNotificationContent()
            content.title = title(for: notification)
            content.body = body(for: notification)
            if settings.completionSoundEnabled {
                content.sound = .default
            }
            // 一批任务合成一条通知时，点击回到第一个完成的视频。
            if let itemID = notification.libraryItemIDs.first {
                content.userInfo = CompletionNotificationPayload(libraryItemID: itemID).userInfo
            }
            // 提示音随通知一起响；通知发不出去（比如用户没允许）时，才由 App 自己响一声。
            Task { [post, playSound, canPost, coverFile, resultIsOnScreen] in
                guard await canPost() else {
                    if settings.completionSoundEnabled { playSound() }
                    return
                }
                var cover: URL?
                if let coverURL = notification.coverURL { cover = await coverFile(coverURL) }
                // 等封面时用户可能已经回到窗口：系统这时不会弹也不会响，由 App 自己响。
                if resultIsOnScreen() {
                    if let cover { try? FileManager.default.removeItem(at: cover) }
                    if settings.completionSoundEnabled { playSound() }
                    return
                }
                if let cover, let attachment = try? UNNotificationAttachment(identifier: "cover", url: cover) {
                    content.attachments = [attachment]
                }
                let posted = await post(UNNotificationRequest(
                    identifier: "moongate.queue-complete.\(UUID().uuidString)",
                    content: content,
                    trigger: nil
                ))
                // 系统收下通知时会把图片移走；没收下就自己清掉。
                if let cover { try? FileManager.default.removeItem(at: cover) }
                if !posted, settings.completionSoundEnabled { playSound() }
            }
        } else if settings.completionSoundEnabled {
            playSound()
        }
    }

    func title(for notification: QueueCompletionNotification) -> String {
        // Nothing finished: the tasks stopped to ask which subtitle to use.
        if notification.completedCount == 0, notification.waitingForChoiceCount > 0 {
            return CoreL10n.t(L.PlatformSubtitles.waitingForChoice)
        }
        if notification.completedCount == 1 {
            return CoreL10n.text(en: "Download complete", zhHans: "下载完成", zhHant: "下載完成")
        }
        return CoreL10n.text(
            en: "\(notification.completedCount) downloads complete",
            zhHans: "\(notification.completedCount) 个下载已完成",
            zhHant: "\(notification.completedCount) 個下載已完成"
        )
    }

    func body(for notification: QueueCompletionNotification) -> String {
        let waiting = notification.waitingForChoiceCount
        if notification.completedCount == 0, waiting > 0 {
            if waiting == 1, let title = notification.titles.first { return title }
            return CoreL10n.t(L.PlatformSubtitles.waitingCount, waiting)
        }
        let finished = finishedBody(for: notification)
        guard waiting > 0 else { return finished }
        return finished + "\n" + CoreL10n.t(L.PlatformSubtitles.waitingAlso, waiting)
    }

    /// One video: its title. Several: the first title and how many. Then what
    /// is still left: subtitles not finished, and tasks that need attention.
    private func finishedBody(for notification: QueueCompletionNotification) -> String {
        var lines: [String] = []
        let partial = notification.partialFailureCount
        if notification.completedCount == 1, let title = notification.titles.first {
            lines.append(title)
            if partial > 0 { lines.append(CoreL10n.t(L.Library.notifySubtitlesUnfinished)) }
        } else {
            if let first = notification.titles.first {
                lines.append(CoreL10n.t(L.Library.notifySeveralDone, first, notification.completedCount))
            }
            if partial > 0 { lines.append(CoreL10n.t(L.Library.notifySubtitlesUnfinishedCount, partial)) }
        }
        if notification.failedCount > 0 {
            lines.append(CoreL10n.t(L.Library.notifyAlsoNeedsAttention, notification.failedCount))
        }
        return lines.joined(separator: "\n")
    }
}

/// 下载队列在 App 里的样子。流水线本身是 MoongateCore 的 `PipelineRunner`
/// （Sources/MoongateCore/Pipeline/PipelineRunner.swift）。这里把它的 `items` 和
/// `exportJobs` 同步镜像成 `@Published`：runner 每改一次，这里恰好发布一次，顺序不变。
/// 只有 App 才有的部分留在这里：访达定位、系统播放器的 H.265 标签探测和通知中心。
@MainActor
final class QueueManager: ObservableObject {
    typealias ItemStage = PipelineRunner.ItemStage
    typealias PostDownloadProcessingKind = PipelineRunner.PostDownloadProcessingKind
    typealias QueueLoginPrompt = PipelineRunner.QueueLoginPrompt
    typealias QueueItem = PipelineItem
    typealias ExportJob = PipelineRunner.ExportJob
    typealias DownloadProgressState = PipelineRunner.DownloadProgressState

    /// The pipeline this adapter mirrors.
    let runner: PipelineRunner

    /// Mirrored from the runner. A write here (tests edit items in place) goes straight to
    /// the runner and is published once.
    @Published var items: [QueueItem] = [] {
        didSet {
            if !submittedLinks.isEmpty {
                let ids = Set(items.lazy.filter { $0.stage.isOpen }.map(\.id))
                submittedLinks = submittedLinks.filter { ids.contains($0.key) }
            }
            guard !isMirroringRunner else { return }
            let wasForwarding = isForwardingToRunner
            isForwardingToRunner = true
            defer { isForwardingToRunner = wasForwarding }
            runner.items = items
        }
    }
    @Published private(set) var exportJobs: [ExportJob] = []
    private var isMirroringRunner = false
    private var isForwardingToRunner = false
    // Exact pasted links only, tied to actual live jobs. Never persisted or
    // reconstructed from the resolved download URL of a restored job.
    private var submittedLinks: [UUID: String] = [:]

    static let videoExtensions = PipelineRunner.videoExtensions

    init(
        engine: any DownloadEngine = makeDefaultEngine(),
        localASRGenerator: (any LocalASRSubtitleGenerator)? = nil,
        cloudASRGenerator: (any CloudASRSubtitleGenerator)? = nil,
        localASRRunProvider: ((AppSettings) -> (any LocalASRSubtitleGenerator)?)? = nil,
        cloudASRRunProvider: ((AppSettings, (any LocalASRSubtitleGenerator)?) -> (any CloudASRSubtitleGenerator)?)? = nil,
        completionNotifier: (any QueueCompletionNotifying)? = nil,
        makeTranslator: @escaping (AppSettings) -> any SubtitleTranslator = { MoongateCore.makeTranslator(settings: $0) },
        makeBurner: @escaping () -> any SubtitleBurner = { MoongateCore.makeBurner() },
        needsHEVCRelabel: @escaping (URL) async -> Bool = { await EmbeddedPlayback.needsHEVCRelabel($0) }
    ) {
        runner = PipelineRunner(
            engine: engine,
            localASRGenerator: localASRGenerator,
            cloudASRGenerator: cloudASRGenerator,
            localASRRunProvider: localASRRunProvider,
            cloudASRRunProvider: cloudASRRunProvider,
            completionNotifier: completionNotifier,
            makeTranslator: makeTranslator,
            makeBurner: makeBurner,
            needsHEVCRelabel: needsHEVCRelabel
        )
        // The runner calls these synchronously inside its own mutation, before it goes on
        // (completion notifications run after), so subscribers see the same order as before.
        runner.onChange = { [weak self] items in
            guard let self, !self.isForwardingToRunner else { return }
            let wasMirroring = self.isMirroringRunner
            self.isMirroringRunner = true
            defer { self.isMirroringRunner = wasMirroring }
            self.items = items
        }
        runner.onExportChange = { [weak self] jobs in
            self?.exportJobs = jobs
        }
    }

    // MARK: - Software playback (TV4)

    /// How long background conversions stay lowered after the app stopped
    /// drawing a video, so a pause or a skip does not bounce their priority.
    var softwarePlaybackLinger: Duration = .seconds(2)
    private var softwarePlaybackLingerTask: Task<Void, Never>?

    /// Read-only observation of one recorded timer; only QueueManager can cancel it.
    struct SoftwarePlaybackLingerObservation {
        let isCancelled: @MainActor () -> Bool
        let waitForCompletion: @MainActor () async -> Void
    }

    var softwarePlaybackLingerObservation: SoftwarePlaybackLingerObservation? {
        guard let pending = softwarePlaybackLingerTask else { return nil }
        return SoftwarePlaybackLingerObservation(isCancelled: { pending.isCancelled },
                                                 waitForCompletion: { await pending.value })
    }

    /// The player draws a video itself and plays it (true), or stopped doing so.
    /// Background conversions are lowered at once and restored a moment later.
    func softwarePlaybackChanged(_ active: Bool) {
        softwarePlaybackLingerTask?.cancel()
        softwarePlaybackLingerTask = nil
        guard !active else { return runner.setSoftwarePlaybackActive(true) }
        guard runner.softwarePlaybackActive else { return }
        softwarePlaybackLingerTask = Task { [weak self] in
            guard let linger = self?.softwarePlaybackLinger else { return }
            try? await Task.sleep(for: linger)
            guard !Task.isCancelled, let self else { return }
            self.softwarePlaybackLingerTask = nil
            self.runner.setSoftwarePlaybackActive(false)
        }
    }

    // MARK: - Settings and injection points

    var loginRetrySignal: Int { runner.loginRetrySignal }

    var maxConcurrentDownloads: Int {
        get { runner.maxConcurrentDownloads }
        set { runner.maxConcurrentDownloads = newValue }
    }

    var maxConcurrentBurns: Int {
        get { runner.maxConcurrentBurns }
        set { runner.maxConcurrentBurns = newValue }
    }

    var components: (any DownloadComponentPreparing)? {
        get { runner.components }
        set { runner.components = newValue }
    }

    var availableCapacity: (URL) -> Int64? {
        get { runner.availableCapacity }
        set { runner.availableCapacity = newValue }
    }

    var retrySettingsRefresher: (@MainActor (AppSettings) -> AppSettings)? {
        get { runner.retrySettingsRefresher }
        set { runner.retrySettingsRefresher = newValue }
    }

    /// Whether on-screen text screenshots may be uploaded right now (see the runner).
    var screenshotUploadAllowed: (@MainActor () -> Bool)? {
        get { runner.screenshotUploadAllowed }
        set { runner.screenshotUploadAllowed = newValue }
    }

    /// Whether the song title may go to LRCLIB right now (see the runner).
    var lyricsReferenceAllowed: (@MainActor () -> Bool)? {
        get { runner.lyricsReferenceAllowed }
        set { runner.lyricsReferenceAllowed = newValue }
    }

    var makeExportBurner: () -> any SubtitleBurner {
        get { runner.makeExportBurner }
        set { runner.makeExportBurner = newValue }
    }

    var hasLocalASRGenerator: Bool { runner.hasLocalASRGenerator }
    var hasCloudASRGenerator: Bool { runner.hasCloudASRGenerator }

    func syncLocalASRGenerator(from settings: AppSettings) {
        runner.syncLocalASRGenerator(from: settings)
    }

    func syncCloudASRGenerator(from settings: AppSettings) {
        runner.syncCloudASRGenerator(from: settings)
    }

    /// See `PipelineRunner.usesAutomaticMediaHandling`. The app turns it on.
    var usesAutomaticMediaHandling: Bool {
        get { runner.usesAutomaticMediaHandling }
        set { runner.usesAutomaticMediaHandling = newValue }
    }

    func syncConcurrency(from settings: AppSettings) {
        runner.syncConcurrency(from: settings)
    }

    // MARK: - Queue state

    var openTaskCount: Int { runner.openTaskCount }
    var pausedOpenTaskCount: Int { runner.pausedOpenTaskCount }
    var hasFinishedItems: Bool { runner.hasFinishedItems }
    var progressSnapshot: QueueProgressSnapshot { runner.progressSnapshot }

    func canRetryWithLocalASR(_ id: UUID) -> Bool {
        runner.canRetryWithLocalASR(id)
    }

    func hasOpenDuplicate(videoID: String, sourceURL: String, formatID: String) -> Bool {
        runner.hasOpenDuplicate(videoID: videoID, sourceURL: sourceURL, formatID: formatID)
    }

    func activeAddIntake() -> AddQueue.ActiveIntake {
        let ids = items.filter { $0.stage.isOpen }.map(\.id)
        return AddQueue.ActiveIntake(
            links: Set(submittedLinks.values),
            includesUntrackedJobs: ids.contains { submittedLinks[$0] == nil }
        )
    }

    func componentRepair(for id: UUID) -> DownloadComponentRepair? {
        runner.componentRepair(for: id)
    }

    func exportJob(forLibraryItem itemID: UUID) -> ExportJob? {
        runner.exportJob(forLibraryItem: itemID)
    }

    // MARK: - Adding and starting

    @discardableResult
    func updateQueuedConfiguration(
        id: UUID,
        request: DownloadRequest,
        mode: ChineseSubtitleMode,
        settings: AppSettings
    ) -> Bool {
        runner.updateQueuedConfiguration(id: id, request: request, mode: mode, settings: settings)
    }

    @discardableResult
    func enqueue(
        info: VideoInfo,
        request: DownloadRequest,
        chineseMode: ChineseSubtitleMode,
        settings: AppSettings,
        libraryItemID: UUID? = nil,
        libraryVersionID: UUID? = nil,
        startImmediately: Bool = true,
        submittedLink: String? = nil
    ) -> UUID {
        let id = runner.enqueue(
            info: info,
            request: request,
            chineseMode: chineseMode,
            settings: settings,
            libraryItemID: libraryItemID,
            libraryVersionID: libraryVersionID,
            startImmediately: startImmediately
        )
        if let submittedLink, items.contains(where: { $0.id == id && $0.stage.isOpen }) {
            submittedLinks[id] = submittedLink
        }
        return id
    }

    @discardableResult
    func enqueueReprocess(
        info: VideoInfo,
        request: DownloadRequest,
        chineseMode: ChineseSubtitleMode,
        settings: AppSettings,
        existingFiles: [URL],
        libraryItemID: UUID,
        libraryVersionID: UUID,
        reuseExistingArtifacts: Bool,
        playbackConversionKeptOriginal: Bool = false,
        inheritedTranscriptionModel: String? = nil,
        declinesLyricsReference: Bool = false,
        startImmediately: Bool = true
    ) -> UUID {
        runner.enqueueReprocess(
            info: info,
            request: request,
            chineseMode: chineseMode,
            settings: settings,
            existingFiles: existingFiles,
            libraryItemID: libraryItemID,
            libraryVersionID: libraryVersionID,
            reuseExistingArtifacts: reuseExistingArtifacts,
            playbackConversionKeptOriginal: playbackConversionKeptOriginal,
            inheritedTranscriptionModel: inheritedTranscriptionModel,
            declinesLyricsReference: declinesLyricsReference,
            startImmediately: startImmediately
        )
    }

    @discardableResult
    func start(id: UUID) -> Bool {
        runner.start(id: id)
    }

    @discardableResult
    func startAll() -> Int {
        runner.startAll()
    }

    // MARK: - Export

    @discardableResult
    func startExport(
        libraryItemID: UUID,
        libraryVersionID: UUID,
        video: URL,
        subtitle: URL,
        subtitleText: String? = nil,
        overlay: BurnOverlay? = nil,
        settings: AppSettings,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    ) -> UUID? {
        runner.startExport(
            libraryItemID: libraryItemID,
            libraryVersionID: libraryVersionID,
            video: video,
            subtitle: subtitle,
            subtitleText: subtitleText,
            overlay: overlay,
            settings: settings,
            completion: completion
        )
    }

    func cancelExport(id: UUID) {
        runner.cancelExport(id: id)
    }

    // MARK: - Controls

    @discardableResult
    func pause(_ id: UUID) -> Bool {
        runner.pause(id)
    }

    @discardableResult
    func resume(_ id: UUID) -> Bool {
        runner.resume(id)
    }

    /// The person said yes to the paid step the task stopped before.
    @discardableResult
    func confirmPaid(_ id: UUID) -> Bool {
        runner.continueAfterConfirmation(id)
    }

    func cancel(_ id: UUID) {
        runner.cancel(id)
    }

    func remove(_ id: UUID) {
        runner.remove(id)
    }

    func retryFailedNeedingLogin(site: String?) {
        runner.retryFailedNeedingLogin(site: site)
    }

    /// Use the video's own target-language subtitle, or translate with AI.
    @discardableResult
    func choosePlatformTargetSubtitle(_ id: UUID, use: PlatformTargetSubtitleUse) -> Bool {
        runner.choosePlatformTargetSubtitle(id, use: use)
    }

    func retry(_ id: UUID) {
        runner.retry(id)
    }

    func retryWithLocalASR(_ id: UUID) {
        runner.retryWithLocalASR(id)
    }

    @discardableResult
    func retryRepairingComponents(_ id: UUID, repair: DownloadComponentRepair) -> Bool {
        runner.retryRepairingComponents(id, repair: repair)
    }

    /// 在访达中选中该项的产物（烧录视频排第一）。
    func revealInFinder(_ id: UUID) {
        guard let target = items.first(where: { $0.id == id }), !target.resultFiles.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(target.resultFiles)
    }

    // MARK: - Policies (the runner owns them)

    static func loginPrompt(from error: Error) -> QueueLoginPrompt? {
        PipelineRunner.loginPrompt(from: error)
    }

    static func openTaskCount(in items: [QueueItem]) -> Int {
        PipelineRunner.openTaskCount(in: items)
    }

    static func mayRemoveConversionSource(_ video: URL, initialFiles: [URL], downloadedVideo: URL?) -> Bool {
        PipelineRunner.mayRemoveConversionSource(video, initialFiles: initialFiles, downloadedVideo: downloadedVideo)
    }

    static func nextDownloadProgressState(_ current: DownloadProgressState, incoming: Double?) -> DownloadProgressState {
        PipelineRunner.nextDownloadProgressState(current, incoming: incoming)
    }

    static func reportsDataTransfer(speedText: String?) -> Bool {
        PipelineRunner.reportsDataTransfer(speedText: speedText)
    }

    nonisolated static func subtitleDocumentSidecar(
        forTranslatedSubtitle translatedSubtitle: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        PipelineRunner.subtitleDocumentSidecar(forTranslatedSubtitle: translatedSubtitle, fileManager: fileManager)
    }

    nonisolated static func isRetainedAcrossSourceRefresh(_ file: URL) -> Bool {
        PipelineRunner.isRetainedAcrossSourceRefresh(file)
    }
}
