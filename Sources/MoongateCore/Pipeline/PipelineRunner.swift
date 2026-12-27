import Foundation

/// 下载队列。每个 QueueItem 是一条「下载 →[翻译]→[烧录]」完整流水线，
/// 持有独立的 TaskControlToken，可随时独立暂停 / 恢复 / 取消，并发执行互不阻塞；
/// 三个阶段各有并发上限（下载/压制可在设置里调，翻译固定 2 防网关限流），
/// 暂停会让出占用的下载/压制槽位给其它任务，恢复时重新排队领取。
@MainActor
public final class PipelineRunner {

    /// 队列项当前所处阶段。暂停态不单列，由 QueueItem.isPaused 叠加表示。
    public enum ItemStage: Equatable {
        case queued
        case cancelling
        case downloading
        case translating
        case burning
        case done
        case failed(String)
        case cancelled

        public var isOpen: Bool {
            switch self {
            case .queued, .cancelling, .downloading, .translating, .burning: true
            case .done, .failed, .cancelled: false
            }
        }

        public var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    public enum PostDownloadProcessingKind: Equatable {
        case generic
        case transcoding
    }

    /// 下载/处理阶段的「需要登录该站点」信号。从 MoongateError 提取，供 QueueItemView 显示登录按钮。
    public struct QueueLoginPrompt: Equatable {
        public let site: String
        public let loginURL: URL?
    }

    /// 从错误中提取登录提示：仅登录类错误（siteCookieRequired / loginRequired）返回非 nil。
    /// 引擎在子进程边界抛出的是 `ClassifiedError`，它带着原来的 MoongateError，先解包。
    public static func loginPrompt(from error: Error) -> QueueLoginPrompt? {
        switch error.legacyMoongateError {
        case .siteCookieRequired(let site, let url, _)?:
            return QueueLoginPrompt(site: site, loginURL: URL(string: url))
        case .loginRequired(let site)?:
            return QueueLoginPrompt(site: site, loginURL: nil)
        default:
            return nil
        }
    }

    public typealias QueueItem = PipelineItem

    public struct PipelineItem: Identifiable {
        public let id: UUID
        /// Durable-library identity. Normal downloads use a new item id; a
        /// reprocess task uses a fresh queue id but retains its parent item id.
        public let libraryItemID: UUID
        /// Stable output-version identity used by the library projection. It is
        /// separate from QueueItem.id so reprocessing never overwrites v1.
        public let libraryVersionID: UUID
        public let title: String
        public let thumbnailURL: URL?
        public let info: VideoInfo
        public var request: DownloadRequest
        public var chineseMode: ChineseSubtitleMode
        /// 待开始时可编辑；`start(id:)` 会在后续生命周期切片中冻结为运行快照。
        public var settings: AppSettings
        public var stage: ItemStage
        /// 0...1；nil 表示不确定（处理 / 翻译启动等）
        public var progress: Double?
        /// 整条任务的 0...1 进度；跨下载 / 转码 / 翻译 / 烧录保持单调。
        public var overallProgress: Double?
        public var speedText: String?
        /// 收到过多少次「确实有数据在传」的下载回调。没有百分比的下载靠它区分在下载和卡住。
        /// 直播由 ffmpeg 下载，中途没有回调；断流后 ffmpeg 仍不停输出状态，引擎的停滞看门狗也不会触发，
        /// 所以不能把「下载中」一律当作有进展，直播仍受 30 分钟规则约束。
        public var transferTicks = 0
        public var remainingSeconds: Double?
        public var remainingIsApproximate: Bool = false
        public var isEstimatingRemaining: Bool = false
        public var progressPhase: QueueProgressPhase?
        public var progressPlan: QueueProgressPlan
        public var workPlan: TaskWorkPlan
        /// 暂停 / 部分成功 / 失败原因等附加说明
        public var statusText: String?
        /// 已落盘的产物（下载文件、译文、烧录视频）
        public var resultFiles: [URL]
        /// The video this task downloaded itself. A conversion may remove it
        /// afterwards; files the task merely started from stay.
        public var downloadedVideo: URL?
        /// A conversion started and has not finished. A retry then converts
        /// the file that is already here instead of downloading it again.
        public var isConversionPending = false
        /// How far the 2K/4K playback conversion is (0...1) while it runs behind another
        /// step: subtitles are recognised and translated meanwhile. nil while no
        /// conversion runs in the background, and while the task waits for it in front.
        /// In memory only.
        public var backgroundConversionProgress: Double? = nil
        /// The H.265 file a background playback conversion finished before the task took
        /// it into its files (it does so at its next step). The job record keeps it, so a
        /// task resumed after a force quit takes it instead of converting again.
        public var conversionOutput: URL? = nil
        /// 仅在对应引擎真正被调用后写入。配置模型与实际调用模型
        /// 分开保存，避免资料库把待开始草稿误标为已执行的模型。
        public var executedModels: LibraryActualModels = .init()
        /// The recognition model that made the recognized subtitle this task starts
        /// from (a reprocess, or a retry that keeps its files). nil when the task
        /// recognizes speech itself or starts from no recognized subtitle. The
        /// library names it when no recognition ran in this task.
        public var inheritedTranscriptionModel: String? = nil
        /// The person asked for this task to translate without public lyrics ("translate
        /// again without lyrics"); its settings have the lyrics reference off too. The
        /// library records the version as `"off"`, so its reprocesses do the same.
        public var declinesLyricsReference = false
        public var isPaused: Bool
        /// In memory only. A resumed row can remain parked on its old stage
        /// while the same attempt waits to take back the slot it released.
        var resumeSlotWaitGeneration: Int? = nil

        public var isWaitingForResumeSlot: Bool {
            guard resumeSlotWaitGeneration == generation, !isPaused, !control.isCancelled else { return false }
            switch stage {
            case .queued, .downloading, .translating, .burning: return true
            case .cancelling, .done, .failed, .cancelled: return false
            }
        }
        /// The ordinary foreground acquire has registered a waiter. Kept
        /// separately from taking a released slot back after explicit Resume.
        var stageSlotWait: (generation: Int, receipt: UUID)? = nil

        public var isWaitingForStageSlot: Bool {
            guard stageSlotWait?.generation == generation, !isPaused, !control.isCancelled else { return false }
            switch stage {
            case .queued, .downloading, .translating, .burning: return true
            case .cancelling, .done, .failed, .cancelled: return false
            }
        }

        /// 下载已 100%、正在合并/转码/字幕转换（progress 为 nil 但仍处于 .downloading）。
        /// UI 据此显示「处理中…」而非「下载中…」（避免像卡死）。
        public var isPostDownloadProcessing: Bool = false
        public var postDownloadProcessingKind: PostDownloadProcessingKind?
        /// 部分成功：视频已下载但字幕处理失败（done 态显示「重试字幕处理」按钮）。
        public var partialFailure: Bool = false
        /// 完成后检测到字幕时序可能不可靠（多为平台滚动字幕的 10ms 闪现），建议用本地 Whisper 重跑。
        public var timingWarning: Bool = false
        /// 下载后源质量解析的结果：实际选中的源、是否回退到本地识别、回退原因。供 UI 展开区显示。
        public var resolvedSubtitleSource: ResolvedSubtitleSource? = nil
        /// 面向用户的源说明（如“平台字幕质量较差，已自动改用本地识别”）。nil 时不显示。
        public var subtitleSourceNote: String? = nil
        /// 画面翻译和名词注释这两步留下的说明（没完成的原因、模型不收图等），两条都有时用
        /// 「 · 」连起来。它们不让任务失败，完成时接在状态说明后面。nil：没开这些功能，或一切顺利。
        public var screenTextNote: String? = nil
        /// Set when a 2K/4K "Automatic" download could not be converted to H.265 for
        /// playback: the original file is kept and this says so. Shown after the status
        /// like `screenTextNote`; it never fails the task.
        public var playbackConversionNote: String? = nil
        /// 失败态若为「需要登录该站点」：记录站点 host 与登录起始 URL，供 UI 显示登录按钮并在登录后自动重试。
        /// nil 表示这不是登录类失败（走普通重试）。
        public var needsLogin: QueueLoginPrompt? = nil
        /// Set while the item waits for download components to be prepared or updated.
        public var componentActivity: ComponentActivity? = nil
        /// The classified cause of the last failure, when the code that failed knew it.
        /// In memory only, and read only while the stage is `.failed`. The fix action and
        /// the library's failure kind come from it alone, never from the failure text.
        public var failure: MoongateCore.Failure? = nil
        /// The cloud-recognition subtitle this run already paid for, once that stage finished.
        /// Read only by the job record, so a resumed task does not pay for it twice.
        public var cloudRecognitionSubtitle: URL? = nil
        /// The translated subtitle this run already paid for, once translation finished.
        public var translatedSubtitle: URL? = nil
        /// A task resumed after a force quit that stopped before a paid stage: it waits
        /// for the person to say Continue (the stage is `.failed` with a one-line reason).
        public var awaitingPaidConfirmation: JobRecord.PaidStage? = nil
        /// The run reached the translation step while the person had not yet said whether
        /// to use the video's own target-language subtitle or translate with AI. Like
        /// `awaitingPaidConfirmation` the stage is `.failed` with a one-line reason;
        /// `choosePlatformTargetSubtitle(_:use:)` carries on.
        public var awaitingSubtitleSourceChoice = false
        /// The translation of this run is the video's own target-language subtitle; no
        /// translation service was called.
        public var usedPlatformTranslation = false
        /// `"lrclib:<id>"` when the translation was checked against public lyrics
        /// (read from the subtitle document, also for a reused translation).
        public var lyricsReferenceSource: String? = nil
        /// With `lyricsReferenceSource`: how many shown cues took their text from the lyrics.
        public var lyricsChangedCueCount: Int? = nil
        /// Paid stages this task has started, noted on disk before each one starts (see
        /// `notePaidStageStarting`). A resumed task asks before these again, and only these.
        public var paidStagesStarted: Set<JobRecord.PaidStage> = []
        /// Set only on a task resumed from its job record after a force quit. nil: a
        /// normal run, which never asks before a paid stage.
        public var resumePlan: PipelineResumePlan? = nil
        /// 本项流水线的控制令牌；retry 时换新的（旧的已 cancel）。
        public var control: TaskControlToken
        /// 流水线代际：每次 enqueue/retry 递增；@MainActor 写回前校验，作废陈旧回调。
        public var generation: Int = 0
        /// 重新处理任务可跳过网络下载，但仍会在启动时按冻结配置执行后处理。
        public var skipDownloadWhenStarted: Bool
        public var task: Task<Void, Never>?

        /// A queued item is editable only before its processing task is
        /// created. A slot-waiting task intentionally keeps `.queued` until
        /// its download stage begins, so the task reference is the stable
        /// boundary between a deferred draft and an already frozen run.
        public var isDeferredDraft: Bool { stage == .queued && task == nil }

        /// 防休眠判断用的快照：草稿、已暂停、正在取消和已结束的任务都不算在运行。
        public var keepAwakeActivity: KeepAwakeTracker.TaskActivity {
            let isWorking: Bool
            switch stage {
            case .queued: isWorking = !isDeferredDraft
            case .downloading, .translating, .burning: isWorking = true
            case .cancelling, .done, .failed, .cancelled: isWorking = false
            }
            return KeepAwakeTracker.TaskActivity(
                id: id,
                isRunning: isWorking && !isPaused,
                stage: "\(stage)/\(progressPhase?.rawValue ?? "")/\(isPostDownloadProcessing)"
                    // A conversion behind another step counts as progress too: the step in
                    // front may wait for a slot for longer than the stall limit.
                    + (backgroundConversionProgress.map { "/conversion \(Int(($0 * 100).rounded(.down)))" } ?? ""),
                progress: progress,
                transferTicks: transferTicks
            )
        }

        @MainActor
        public var canRetryWithLocalASR: Bool {
            guard case .done = stage else { return false }
            return resultFiles.contains {
                PipelineRunner.videoExtensions.contains($0.pathExtension.lowercased())
            }
        }

        public mutating func clearProgress(resetOverall: Bool = false) {
            progress = nil
            speedText = nil
            remainingSeconds = nil
            remainingIsApproximate = false
            isEstimatingRemaining = false
            progressPhase = nil
            if resetOverall { overallProgress = nil }
        }

        public mutating func completeProgress() {
            clearProgress()
            overallProgress = 1
        }
    }

    /// A single pipeline attempt. The queue item stays editable only until this
    /// context is created; later updates must not leak into an already-started
    /// Task, including one that has not yet reached its first await.
    struct RunContext {
        let id: UUID
        let generation: Int
        let control: TaskControlToken
        let snapshot: ProcessingSnapshot
        let asr: ASRRunResources
        /// nil for every run except one resumed after a force quit.
        let resume: PipelineResumePlan?

        var request: DownloadRequest { snapshot.request }
        var mode: ChineseSubtitleMode { snapshot.mode }
        var settings: AppSettings { snapshot.settings }
        var skipDownload: Bool { snapshot.skipDownload }
        var initialFiles: [URL] { snapshot.initialFiles }
    }

    /// ASR can be reconfigured in Settings while another item is running.
    /// Keep the concrete generators in the run context so that a started task
    /// never changes model or transport half-way through its pipeline.
    struct ASRRunResources {
        let local: (any LocalASRSubtitleGenerator)?
        let cloud: (any CloudASRSubtitleGenerator)?
        let localModelLabel: String?
        let cloudModelLabel: String?
    }

    public var items: [QueueItem] = [] {
        didSet {
            onChange?(items)
            jobRecorder?.observe(items)
        }
    }
    /// Called once after every change of `items`, before anything else reacts to it.
    public var onChange: (([QueueItem]) -> Void)?
    /// Keeps `jobs.json` in step with the started, unfinished items (debounced). nil: no
    /// job records (tests, the CLI).
    public var jobRecorder: PipelineJobRecorder? {
        didSet { jobRecorder?.observe(items) }
    }
    /// 每次「登录成功后重试」被调用时递增。新建下载据此分辨登录窗是保存成功还是被取消，
    /// 不携带任何站点或 Cookie 信息。
    public private(set) var loginRetrySignal = 0

    /// 同时下载数（设置变更时由 ViewModel 同步；调大即时生效）。
    public var maxConcurrentDownloads: Int {
        didSet { downloadPool.wakeAll() }
    }
    /// 同时压制数（设置里的原始值）。
    public var maxConcurrentBurns: Int {
        didSet { burnPool.wakeAll() }
    }
    /// 实际压制并发上限：硬件编码后端时比原始值多放一路（编码走媒体引擎、不占 CPU），
    /// 软件后端时等于原始值。由 syncConcurrency 从 settings.effectiveMaxConcurrentBurns 同步。
    private var effectiveBurnCapacity: Int {
        didSet { if effectiveBurnCapacity != oldValue { burnPool.wakeAll() } }
    }

    private let engine: any DownloadEngine
    lazy var downloadPool = StageSlotPool { [weak self] in self?.maxConcurrentDownloads ?? 3 }
    private lazy var burnPool = StageSlotPool { [weak self] in self?.effectiveBurnCapacity ?? 2 }
    /// 翻译并发固定 2（每项内部还有 3 路分块并行，再高容易撞网关限流）。
    private lazy var translatePool = StageSlotPool { 2 }
    /// 画面识别在本机跑，一次只跑一个（它自己就把 CPU / 神经引擎用满了）。
    private lazy var screenTextPool = StageSlotPool { 1 }
    /// 正在占用槽位的项（暂停让位 / 阶段结束释放用）。带代际：重试后旧流水线的
    /// 延迟释放不得动新代际刚领到的槽位。
    var holdingPool: [UUID: (generation: Int, pool: StageSlotPool)] = [:]
    /// 暂停时让出的槽位池：恢复时需先重新领到槽位再 SIGCONT。
    var resumePool: [UUID: (generation: Int, pool: StageSlotPool)] = [:]
    /// The 2K/4K playback conversion each running task has behind its other steps (see
    /// `PipelineRunner+BackgroundConversion.swift`).
    var backgroundConversions: [UUID: BackgroundPlaybackConversion] = [:]
    /// Playback conversions that run in front (the run can use cloud
    /// recognition): lowered like the background ones while the app draws a
    /// video itself, and only for as long as they convert.
    var foregroundPlaybackConversions: [UUID: TaskControlToken] = [:]
    /// The app is drawing a video itself (TV4): background conversions run in the
    /// background band meanwhile (`setSoftwarePlaybackActive`).
    public internal(set) var softwarePlaybackActive = false
    /// The download slot a background conversion holds, like `holdingPool` for the steps
    /// in front, and the one it gave up while its task is paused, like `resumePool`.
    var conversionHolding: [UUID: (generation: Int, pool: StageSlotPool)] = [:]
    var conversionResumePool: [UUID: (generation: Int, pool: StageSlotPool)] = [:]
    /// Which tasks delivered a downloaded file. A second download of the same
    /// video may reuse the file of an earlier one.
    private var downloadedBy: [URL: Set<UUID>] = [:]
    var progressPhaseStarts: [UUID: (generation: Int, phase: QueueProgressPhase, startedAt: Date)] = [:]
    var phaseDurationSamples: [QueueProgressPhase: [Double]] = [:]
    private var localASRGenerator: (any LocalASRSubtitleGenerator)?
    private var cloudASRGenerator: (any CloudASRSubtitleGenerator)?
    private let localASRRunProvider: ((AppSettings) -> (any LocalASRSubtitleGenerator)?)?
    private let cloudASRRunProvider: ((AppSettings, (any LocalASRSubtitleGenerator)?) -> (any CloudASRSubtitleGenerator)?)?
    private let completionNotifier: (any QueueCompletionNotifying)?
    /// The translator of one run (Core's `makeTranslator(settings:)` unless a test injects one).
    private let makeTranslator: (AppSettings) -> any SubtitleTranslator
    /// The burner of one pipeline burn (Core's `makeBurner()` unless a test injects one).
    private let makeBurner: () -> any SubtitleBurner
    /// Whether a downloaded H.265 file needs relabelling for the system player.
    private let needsHEVCRelabel: (URL) async -> Bool
    private var notifiedTerminalIDs = Set<UUID>()

    /// The on-screen text step (画面翻译): Vision on this Mac, then the translation
    /// service. Tests replace it with one built from fakes.
    var screenTextStage = ScreenTextStage()
    /// The term gloss step (名词注释): the translation model picks the terms, DeepSeek's
    /// web search checks them. Tests replace it with one built from fakes.
    var glossStage = GlossStage()
    /// The lyrics reference step (参考公开歌词): LRCLIB, then the reading-space check.
    /// Tests replace it with one built from fakes; the CLI with one caching in its state directory.
    public var lyricsReferenceStage = LyricsReferenceStage()
    /// A run resumed after a force quit does not pay for the on-screen text selection
    /// or the term glosses again on its own. The CLI sets this for `--resume --allow-paid`,
    /// which is the person's consent to pay.
    public var confirmsScreenTextOnResume = false
    /// Asked right before the on-screen texts go to the model: may screenshots be
    /// uploaded *now*? A task froze its settings when it was added, and the person may
    /// have switched to text only (or never agreed) since. Screenshots are sent only when
    /// the task's settings and this both allow it. nil: only the task's settings count.
    public var screenshotUploadAllowed: (@MainActor () -> Bool)?
    /// Asked right before LRCLIB would be: may the song title go out *now*? Like
    /// `screenshotUploadAllowed`, a running or auto-started task froze the setting
    /// when it was added, and the person may have turned 参考公开歌词 off since. The
    /// lookup runs only when the task's settings and this both allow it. nil: only
    /// the task's settings count.
    public var lyricsReferenceAllowed: (@MainActor () -> Bool)?

    /// 视频文件后缀（用于在产物里识别可烧录的视频）
    /// 可播放/可本地重识别判定共用的视频扩展名集合。非 private 以便同 target 的三栏预览
    /// （SplitLayoutView.playableVideo）复用同一份来源，避免两处副本漂移（播放叠层与重识别资格判定不一致）。
    public nonisolated static let videoExtensions: Set<String> = [
        "mp4", "mov", "mkv", "webm", "m4v", "avi", "flv", "ts",
    ]

    /// What the subtitle document beside a translated SRT says about the lyrics it
    /// was checked against; nil when there is no document or it used none.
    public nonisolated static func lyricsReferenceNote(
        forTranslatedSubtitle translatedSubtitle: URL
    ) -> (source: String, changedCueCount: Int, versionMismatch: Bool)? {
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: translatedSubtitle)
        guard let data = try? Data(contentsOf: sidecar),
              let reference = SubtitleDocument.decode(data)?.lyricsReference else { return nil }
        return (reference.sourceValue, reference.changedCueCount, reference.versionMismatch)
    }

    /// Runs the lyrics reference step when it can matter: the setting is on (in the
    /// task and right now), the video came from a public link (an imported file's name
    /// is never sent), the subtitle is this Mac's (or the cloud's) recognition, and the
    /// translator takes reference lyrics. The stage itself checks that it is a song. Shows "looking up
    /// lyrics" meanwhile; never fails the task.
    private func lookUpLyricsReferenceIfNeeded(
        translator: any SubtitleTranslator,
        sourceSubtitle: URL,
        info: VideoInfo,
        settings: AppSettings,
        sourceLanguage: String?,
        timingProfile: SubtitleTimingProfile?,
        id: UUID,
        generation: Int,
        control: TaskControlToken
    ) async -> AcceptedLyricsReference? {
        guard settings.lyricsReferenceEnabled,
              lyricsReferenceAllowed?() ?? true,
              LyricsReferenceStage.isPublicSource(info.sourceURL),
              translator is any LyricsReferenceAwareTranslator,
              LyricsReferenceStage.isRecognizedSubtitle(sourceSubtitle) else { return nil }
        let input = LyricsReferenceStage.Input(
            sourceSubtitle: sourceSubtitle,
            title: info.title,
            uploader: info.uploader,
            mediaDurationSeconds: PlatformSubtitleQualityGate.parseDurationSeconds(info.durationText),
            // "auto" is no language: the stage then reads the one recognition detected
            // from the file name, as `lyrics-check` does.
            languageCode: LyricsReferenceStage.readingLanguage(sourceLanguage: sourceLanguage, sourceSubtitle: sourceSubtitle),
            timingProfile: timingProfile
        )
        let stage = lyricsReferenceStage
        // The status shows only once LRCLIB is really asked (a song with a title).
        let result = await stage.run(input, control: control) { [weak self] in
            await MainActor.run {
                self?.update(id, generation: generation) { $0.statusText = CoreL10n.t(L.Lyrics.searching) }
            }
        }
        update(id, generation: generation) {
            if $0.statusText == CoreL10n.t(L.Lyrics.searching) { $0.statusText = nil }
        }
        return result.accepted
    }

    /// The subtitle document the translator wrote beside `translatedSubtitle`,
    /// when it exists (it is best effort, so it may not).
    public nonisolated static func subtitleDocumentSidecar(
        forTranslatedSubtitle translatedSubtitle: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: translatedSubtitle)
        return fileManager.fileExists(atPath: sidecar.path) ? sidecar : nil
    }

    /// Isolated files a source-quality refresh keeps beside the freshly
    /// downloaded video: subtitles, plus the sidecars the refresh copied with
    /// its translated SRT, the subtitle document and the on-screen text
    /// (otherwise they would sit in vN's folder unrecorded and be left behind
    /// when the item is trashed).
    public nonisolated static func isRetainedAcrossSourceRefresh(_ file: URL) -> Bool {
        ["srt", "vtt", "ass"].contains(file.pathExtension.lowercased())
            || SubtitleDocument.isSidecarFileName(file.lastPathComponent)
            || ScreenTextDocument.isSidecarFileName(file.lastPathComponent)
    }

    public init(
        engine: any DownloadEngine = makeDefaultEngine(),
        localASRGenerator: (any LocalASRSubtitleGenerator)? = nil,
        cloudASRGenerator: (any CloudASRSubtitleGenerator)? = nil,
        localASRRunProvider: ((AppSettings) -> (any LocalASRSubtitleGenerator)?)? = nil,
        cloudASRRunProvider: ((AppSettings, (any LocalASRSubtitleGenerator)?) -> (any CloudASRSubtitleGenerator)?)? = nil,
        completionNotifier: (any QueueCompletionNotifying)? = nil,
        makeTranslator: @escaping (AppSettings) -> any SubtitleTranslator = { MoongateCore.makeTranslator(settings: $0) },
        makeBurner: @escaping () -> any SubtitleBurner = { MoongateCore.makeBurner() },
        needsHEVCRelabel: @escaping (URL) async -> Bool,
        concurrencySettings: AppSettings? = nil
    ) {
        self.engine = engine
        self.makeTranslator = makeTranslator
        self.makeBurner = makeBurner
        self.needsHEVCRelabel = needsHEVCRelabel
        self.localASRGenerator = localASRGenerator
        self.cloudASRGenerator = cloudASRGenerator
        self.localASRRunProvider = localASRRunProvider
        self.cloudASRRunProvider = cloudASRRunProvider
        self.completionNotifier = completionNotifier
        // The CLI passes the settings of its own state directory, so a run never reads the
        // app's settings file; the app reads its own here, as before.
        let settings = concurrencySettings ?? AppSettings.load(readCredentials: false)
        self.maxConcurrentDownloads = settings.maxConcurrentDownloads
        self.maxConcurrentBurns = settings.maxConcurrentBurns
        self.effectiveBurnCapacity = settings.effectiveMaxConcurrentBurns
    }

    /// App-managed yt-dlp and deno. nil: the queue neither prepares nor repairs components
    /// (tests that do not exercise them).
    public var components: (any DownloadComponentPreparing)?
    /// Free space of the disk holding a folder, for the download preflight. Tests inject it.
    public var availableCapacity: (URL) -> Int64? = BurnSpaceCheck.availableCapacity
    /// The codec and size of a downloaded video, for the 2K/4K playback conversion.
    /// Tests inject it.
    var playbackShape: (URL) async -> (codec: String?, width: Int?, height: Int?) = {
        await FFmpegBurner.probeVideoShape(file: $0)
    }
    /// Playback policy depends on the Mac that will play the file. Tests can model
    /// either capability without changing the decoder used by the transcoder.
    var playbackHardwareDecodes: (String) -> Bool = PlaybackConversion.hardwareDecodes
    /// Converts a downloaded video to H.265 with the normal conversion path and returns
    /// the new file; the original is replaced only after success. `sourceIsHDRFallback`
    /// is what counts when ffprobe cannot tell (the request's HDR wish), as in
    /// `transcodeExistingVideoIfNeeded`. Tests inject it.
    var playbackConverter: (
        _ video: URL,
        _ backend: EncodeBackend,
        _ sourceIsHDRFallback: Bool,
        _ control: TaskControlToken,
        _ progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL = { video, backend, sourceIsHDRFallback, control, progress in
        try await Transcoder().transcode(
            inputFile: video, format: .mp4H265, sourceVCodec: nil, sourceIsHDR: sourceIsHDRFallback,
            backend: backend, control: control, progress: progress
        )
    }
    /// Repairs a person asked for with a failed item's fix action. They run on the item
    /// itself, right before its retried download, so it shows 「正在更新下载组件…」.
    private var pendingComponentRepairs: [UUID: (
        repair: DownloadComponentRepair, reason: String, failure: MoongateCore.Failure?
    )] = [:]

    /// Called right before a finished/failed task runs again. The owner uses
    /// it to bring the task's frozen settings snapshot up to date with the
    /// current translation/AI service setup and credentials, so finishing a
    /// setup that a task needed actually reaches the retried run. Per-task
    /// choices stay with the task (see
    /// `QueuedProcessingConfiguration.refreshingServiceSettings`).
    public var retrySettingsRefresher: (@MainActor (AppSettings) -> AppSettings)?

    public var hasLocalASRGenerator: Bool { localASRGenerator != nil }
    public var hasCloudASRGenerator: Bool { cloudASRGenerator != nil }

    public func syncLocalASRGenerator(from settings: AppSettings) {
        localASRGenerator = LocalASRGeneratorFactory.make(settings: settings)
    }

    public func syncCloudASRGenerator(from settings: AppSettings) {
        cloudASRGenerator = CloudASRGeneratorFactory.make(
            settings: settings,
            localASRGenerator: localASRGenerator
        )
    }

    public func canRetryWithLocalASR(_ id: UUID) -> Bool {
        guard let item = item(id) else { return false }
        return item.canRetryWithLocalASR
    }

    /// true（macOS App）：并发数、编码方式和压制画面一律用自动值，见
    /// `AppSettings.automaticMediaHandling(outputFormat:)`；设置里存的旧值不读。
    /// false（CLI、测试）：照旧按设置里的值。改了之后要再调一次 syncConcurrency。
    public var usesAutomaticMediaHandling = false

    /// 这次运行实际用的设置：自动处理时换成自动值，其余各项不变。
    func mediaSettings(_ settings: AppSettings, outputFormat: OutputFormat?) -> AppSettings {
        guard usesAutomaticMediaHandling else { return settings }
        return settings.automaticMediaHandling(outputFormat: outputFormat)
    }

    /// 设置保存后同步并发上限（didSet 会唤醒排队者）。
    public func syncConcurrency(from storedSettings: AppSettings) {
        let settings = mediaSettings(storedSettings, outputFormat: nil)
        if maxConcurrentDownloads != settings.maxConcurrentDownloads {
            maxConcurrentDownloads = settings.maxConcurrentDownloads
        }
        if maxConcurrentBurns != settings.maxConcurrentBurns {
            maxConcurrentBurns = settings.maxConcurrentBurns
        }
        // 后端切换（硬件/软件）会改变有效压制并发，即使原始压制数没变也要同步。
        if effectiveBurnCapacity != settings.effectiveMaxConcurrentBurns {
            effectiveBurnCapacity = settings.effectiveMaxConcurrentBurns
        }
    }

    // MARK: - 槽位辅助

    func runMatches(_ context: RunContext) -> Bool {
        guard let current = item(context.id) else { return false }
        return current.generation == context.generation && current.control === context.control
    }

    func isRunActive(id: UUID, generation: Int, control: TaskControlToken) -> Bool {
        guard let current = item(id) else { return false }
        return current.generation == generation
            && current.control === control
            && !control.isCancelled
            && current.stage != .cancelling
    }

    /// Returns false for an obsolete or cancelled attempt. Cancellation is
    /// settled by runPipelineAndSettle, after any nested slot release has
    /// converged, so the visible state cannot outrun the actual pipeline.
    @discardableResult
    func ensureRunActive(_ context: RunContext) -> Bool {
        isRunActive(id: context.id, generation: context.generation, control: context.control)
    }

    private func finishCancelled(id: UUID, generation: Int) {
        guard let current = item(id), current.generation == generation else { return }
        guard current.control.isCancelled || current.stage == .cancelling else { return }
        update(id, generation: generation) {
            $0.stage = .cancelled
            $0.isPaused = false
            $0.resumeSlotWaitGeneration = nil
            $0.stageSlotWait = nil
            $0.clearProgress()
            $0.statusText = $0.resultFiles.isEmpty
                ? CoreL10n.t(L.Queue.cancelled)
                : CoreL10n.t(L.Queue.cancelledSaved)
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            $0.task = nil
        }
        clearProgressTracking(id)
    }

    private func settleRunCancellationIfNeeded(_ context: RunContext) {
        guard runMatches(context) else { return }
        guard context.control.isCancelled || item(context.id)?.stage == .cancelling else { return }
        finishCancelled(id: context.id, generation: context.generation)
    }

    /// 等槽位（满员时先把状态文案改成等待提示），拿到后按代际登记为持有。
    private func acquireSlot(
        _ pool: StageSlotPool,
        context: RunContext,
        waitingText: String
    ) async throws {
        if !pool.hasFreeSlot {
            update(context.id, generation: context.generation) { $0.statusText = waitingText }
        }
        let receipt = UUID()
        defer {
            // A thrown acquire may be older than the currently observed wait.
            if let current = item(context.id), current.generation == context.generation,
               current.control === context.control, current.stageSlotWait?.receipt == receipt {
                update(context.id, generation: context.generation) { $0.stageSlotWait = nil }
            }
        }
        try await pool.acquire(id: context.id, control: context.control) {
            guard self.ensureRunActive(context) else { return }
            self.update(context.id, generation: context.generation) {
                $0.stageSlotWait = (context.generation, receipt)
            }
        }
        // 等待期间可能已被 retry / remove / cancel：旧代际拿到的槽立即归还，避免错记。
        guard ensureRunActive(context) else {
            pool.release()
            throw MoongateError.cancelled
        }
        // Stages never hold two slots at once. One still noted for this run was taken back
        // by a resume after its step had ended without it: it goes back now, not never.
        if let stale = holdingPool[context.id], stale.generation == context.generation {
            holdingPool.removeValue(forKey: context.id)
            stale.pool.release()
        }
        holdingPool[context.id] = (context.generation, pool)
        update(context.id, generation: context.generation) {
            if $0.stageSlotWait?.receipt == receipt { $0.stageSlotWait = nil }
            if $0.statusText == waitingText { $0.statusText = nil }
        }
    }

    /// 阶段结束（成功或失败）释放槽位；只释放本代际登记的，暂停已让位时自然空操作。
    private func releaseSlot(_ id: UUID, generation: Int) {
        guard let holding = holdingPool[id], holding.generation == generation else { return }
        holdingPool.removeValue(forKey: id)
        holding.pool.release()
    }

    private func wakeFromAllPools(_ id: UUID) {
        downloadPool.wake(id: id)
        burnPool.wake(id: id)
        translatePool.wake(id: id)
        screenTextPool.wake(id: id)
    }

    // MARK: - 派生状态

    /// 未到终态的任务数（queued/downloading/translating/burning，含已暂停）。
    /// 关窗确认据此统计，避免「只剩暂停任务」时静默丢弃。
    public var openTaskCount: Int {
        Self.openTaskCount(in: items) + exportJobs.count
    }

    public static func openTaskCount(in items: [QueueItem]) -> Int {
        items.filter { isOpen($0.stage) }.count
    }

    /// 其中处于暂停态的数量。
    public var pausedOpenTaskCount: Int {
        items.filter { $0.isPaused && Self.isOpen($0.stage) }.count
    }

    private static func isOpen(_ stage: ItemStage) -> Bool {
        stage.isOpen
    }

    /// 存在已到终态（done/failed/cancelled）的项，「清除已完成」入口据此显示。
    public var hasFinishedItems: Bool {
        items.contains { !Self.isOpen($0.stage) }
    }

    public var progressSnapshot: QueueProgressSnapshot {
        QueueProgressEstimator.queueSnapshot(items: items.map { item in
            let terminal = !Self.isOpen(item.stage)
            return TaskProgressSnapshot(
                overallProgress: terminal ? 1 : item.overallProgress,
                remainingSeconds: item.remainingSeconds,
                isEstimatingRemaining: item.isEstimatingRemaining,
                isTerminal: terminal,
                plan: item.progressPlan,
                currentPhase: item.progressPhase,
                workPlan: item.workPlan
            )
        }, phaseMedianDurations: phaseMedianDurations, phaseCapacities: [
            .download: max(1, maxConcurrentDownloads),
            .audioExtract: max(1, maxConcurrentDownloads),
            .speechRecognition: 1,
            .subtitleSegment: 2,
            .transcode: max(1, maxConcurrentDownloads),
            .translate: 2,
            .screenText: 1,
            .glosses: 2,
            .burn: max(1, effectiveBurnCapacity),
        ])
    }

    private var phaseMedianDurations: [QueueProgressPhase: Double] {
        phaseDurationSamples.compactMapValues { samples in
            let valid = samples.filter { $0.isFinite && $0 >= 0 }.sorted()
            guard !valid.isEmpty else { return nil }
            return valid[valid.count / 2]
        }
    }

    private static func progressPlan(for request: DownloadRequest, mode: ChineseSubtitleMode) -> QueueProgressPlan {
        QueueProgressPlan(
            shouldTranscode: Transcoder.needsProcessing(request.outputFormat),
            shouldTranslate: mode.requiresTranslation,
            shouldBurn: mode.requiresBurner
        )
    }

    static func workPlan(
        for request: DownloadRequest,
        mode: ChineseSubtitleMode,
        settings: AppSettings? = nil,
        convertsForPlayback: Bool = false
    ) -> TaskWorkPlan {
        let needsLocalASR = shouldPrepareLocalASRSource(for: request)
        // Weights approximate real wall-clock so the bar tracks time: download, transcription,
        // translation and burn are all multi-minute phases. (Previously speechRecognition=12 vs
        // translate=1 made the bar hit ~87% during transcription, then crawl through the slow
        // translation — looking like it had "reached the translating zone" before transcription
        // finished.)
        return TaskWorkPlan(
            shouldExtractAudio: needsLocalASR,
            shouldRunASR: needsLocalASR,
            shouldSegmentSubtitles: needsLocalASR,
            shouldTranscode: Transcoder.needsProcessing(request.outputFormat) || convertsForPlayback,
            shouldTranslate: mode.requiresTranslation,
            shouldTranslateScreenText: mode.requiresTranslation && settings?.screenTextEnabled == true,
            shouldAnnotateGlosses: mode.requiresTranslation && settings?.glossesEnabled == true,
            shouldBurn: mode.requiresBurner,
            downloadUnits: 2,
            audioExtractUnits: 1,
            speechRecognitionUnits: needsLocalASR ? 6 : 1,
            subtitleSegmentUnits: 1,
            transcodeUnits: 2,
            translateUnits: 6,
            screenTextUnits: 3,
            glossUnits: 2,
            burnUnits: 4
        )
    }

    private static func shouldPrepareLocalASRSource(for request: DownloadRequest) -> Bool {
        if request.subtitleSourcePolicy == .compareLocalASR {
            if let primarySubtitleTrack = request.primarySubtitleTrack {
                return primarySubtitleTrack.sourceKind == .platformAuto
            }
            return request.requestedSubtitleTracks.contains { $0.sourceKind == .platformAuto }
        }
        if let primarySubtitleTrack = request.primarySubtitleTrack {
            return primarySubtitleTrack.sourceKind == .localASR
        }
        let hasNonLocalTrack = request.requestedSubtitleTracks.contains { $0.sourceKind != .localASR }
        return !hasNonLocalTrack && request.requestedSubtitleTracks.contains { $0.sourceKind == .localASR }
    }

    // MARK: - 入队

    /// 去重键：优先 videoID，取不到用 sourceURL + formatID。
    private static func dedupeKey(videoID: String, sourceURL: String, formatID: String) -> String {
        let id = videoID.trimmingCharacters(in: .whitespaces)
        if !id.isEmpty, id != "video" { return "id:" + id }
        return "url:" + sourceURL + "|" + formatID
    }

    /// 队列里是否已有同源且未到终态（非 done/failed/cancelled）的任务。
    public func hasOpenDuplicate(videoID: String, sourceURL: String, formatID: String) -> Bool {
        let key = Self.dedupeKey(videoID: videoID, sourceURL: sourceURL, formatID: formatID)
        return items.contains { item in
            guard Self.isOpen(item.stage) else { return false }
            return Self.dedupeKey(
                videoID: item.info.videoID,
                sourceURL: item.request.url,
                formatID: item.request.formatID
            ) == key
        }
    }

    /// 仅待开始草稿可改配置。运行任务的配置必须由其启动快照决定。
    @discardableResult
    public func updateQueuedConfiguration(
        id: UUID,
        request: DownloadRequest,
        mode: ChineseSubtitleMode,
        settings: AppSettings
    ) -> Bool {
        guard let target = item(id),
              target.stage == .queued,
              target.task == nil,
              !target.control.isCancelled else {
            return false
        }

        update(id) {
            $0.request = request
            $0.chineseMode = mode
            $0.settings = settings
            $0.progressPlan = Self.progressPlan(for: request, mode: mode)
            $0.workPlan = Self.workPlan(for: request, mode: mode, settings: settings)
            $0.clearProgress(resetOverall: true)
            $0.statusText = nil
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
        }
        return true
    }

    @discardableResult
    public func enqueue(
        info: VideoInfo,
        request: DownloadRequest,
        chineseMode: ChineseSubtitleMode,
        settings: AppSettings,
        libraryItemID: UUID? = nil,
        libraryVersionID: UUID? = nil,
        startImmediately: Bool = true
    ) -> UUID {
        let id = UUID()
        let control = TaskControlToken()
        let item = QueueItem(
            id: id,
            libraryItemID: libraryItemID ?? id,
            libraryVersionID: libraryVersionID ?? UUID(),
            title: info.title,
            thumbnailURL: info.thumbnailURL,
            info: info,
            request: request,
            chineseMode: chineseMode,
            settings: settings,
            stage: .queued,
            progress: nil,
            overallProgress: nil,
            speedText: nil,
            remainingSeconds: nil,
            progressPhase: nil,
            progressPlan: Self.progressPlan(for: request, mode: chineseMode),
            workPlan: Self.workPlan(for: request, mode: chineseMode, settings: settings),
            statusText: nil,
            resultFiles: [],
            isPaused: false,
            control: control,
            skipDownloadWhenStarted: false
        )
        items.append(item)
        if startImmediately {
            _ = beginRun(id: id)
        }
        return id
    }

    /// Starts a new processing task from existing artifacts. It uses a new
    /// queue/version id while keeping the original library item id, so the UI
    /// can present the result as v2 instead of replacing v1.
    @discardableResult
    public func enqueueReprocess(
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
        let id = UUID()
        let control = TaskControlToken()
        var item = QueueItem(
            id: id,
            libraryItemID: libraryItemID,
            libraryVersionID: libraryVersionID,
            title: info.title,
            thumbnailURL: info.thumbnailURL,
            info: info,
            request: request,
            chineseMode: chineseMode,
            settings: settings,
            stage: .queued,
            progress: nil,
            overallProgress: nil,
            speedText: nil,
            remainingSeconds: nil,
            progressPhase: nil,
            progressPlan: Self.progressPlan(for: request, mode: chineseMode),
            workPlan: Self.workPlan(for: request, mode: chineseMode, settings: settings),
            statusText: nil,
            resultFiles: existingFiles,
            isPaused: false,
            control: control,
            skipDownloadWhenStarted: reuseExistingArtifacts
        )
        // A reprocess that reuses the previous version's video keeps saying that
        // video is the original a failed playback conversion kept.
        if reuseExistingArtifacts, playbackConversionKeptOriginal {
            item.playbackConversionNote = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
        }
        item.inheritedTranscriptionModel = Self.nonEmptyModel(inheritedTranscriptionModel)
        item.declinesLyricsReference = declinesLyricsReference
        if declinesLyricsReference { item.settings.lyricsReferenceEnabled = false }
        items.append(item)
        if startImmediately {
            _ = beginRun(id: id)
        }
        return id
    }

    // MARK: - Export (m3b)

    /// A burned video being made afterwards from a finished version. It is
    /// not a queue item: it creates no version and copies nothing, so the
    /// library projection never sees it as a new run. It shares the burn
    /// slots with the queue's own burn stages.
    public struct ExportJob: Identifiable, Equatable {
        public let id: UUID
        public let libraryItemID: UUID
        public let libraryVersionID: UUID
        /// 0...1 once the burner reports; nil while it starts.
        public var progress: Double?
        public var isWaitingForSlot: Bool
    }

    public private(set) var exportJobs: [ExportJob] = [] { didSet { onExportChange?(exportJobs) } }
    /// Called once after every change of `exportJobs`.
    public var onExportChange: (([ExportJob]) -> Void)?
    private var exportControls: [UUID: TaskControlToken] = [:]
    /// The burner exports use. Tests put a fake here.
    public var makeExportBurner: () -> any SubtitleBurner = { MoongateCore.makeBurner() }

    public func exportJob(forLibraryItem itemID: UUID) -> ExportJob? {
        exportJobs.first { $0.libraryItemID == itemID }
    }

    /// Burns `subtitle` onto `video` through a burn slot. The result is
    /// written next to `video` only when it is complete (the burner works in
    /// a temporary folder); a failure or a cancel leaves nothing behind.
    /// One export per item at a time: nil when one is already running.
    /// `overlay` adds the translations of on-screen text and the term glosses.
    @discardableResult
    public func startExport(
        libraryItemID: UUID,
        libraryVersionID: UUID,
        video: URL,
        subtitle: URL,
        subtitleText: String? = nil,
        overlay: BurnOverlay? = nil,
        settings: AppSettings,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    ) -> UUID? {
        guard exportJob(forLibraryItem: libraryItemID) == nil else { return nil }
        let id = UUID()
        let control = TaskControlToken()
        exportControls[id] = control
        exportJobs.append(ExportJob(
            id: id,
            libraryItemID: libraryItemID,
            libraryVersionID: libraryVersionID,
            progress: nil,
            isWaitingForSlot: !burnPool.hasFreeSlot
        ))
        let burner = makeExportBurner()
        Task { [weak self] in
            guard let self else { return }
            let result: Result<URL, Error>
            let workDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("moongate-export-\(id.uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: workDirectory) }
            do {
                try await burnPool.acquire(id: id, control: control, respectPause: false)
                defer { burnPool.release() }
                updateExport(id) { $0.isWaitingForSlot = false }
                let burnSubtitle: URL
                if let subtitleText {
                    // Corrected text (M3c), written outside the person's folder.
                    try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
                    burnSubtitle = workDirectory.appendingPathComponent(
                        subtitle.deletingPathExtension().lastPathComponent + ".srt"
                    )
                    try Data(subtitleText.utf8).write(to: burnSubtitle, options: .atomic)
                    // The subtitle document goes beside it, so the burner lays each cue out by
                    // its known translation and original. Best effort: without it the burner
                    // tells the lines apart by script, as before.
                    try? FileManager.default.copyItem(
                        at: SubtitleDocument.sidecarURL(forTranslatedSubtitle: subtitle),
                        to: SubtitleDocument.sidecarURL(forTranslatedSubtitle: burnSubtitle)
                    )
                } else {
                    burnSubtitle = try BurnedExport.burnableSubtitle(subtitle, workDirectory: workDirectory)
                }
                let burned = try await burner.burn(
                    video: video,
                    subtitle: burnSubtitle,
                    maxHeight: mediaSettings(settings, outputFormat: nil).maxBurnHeight,
                    backend: mediaSettings(settings, outputFormat: nil).encodeBackend,
                    alwaysH264: mediaSettings(settings, outputFormat: nil).burnAlwaysH264,
                    control: control,
                    outputTag: CoreL10n.t(L.Queue.subtitleVersionTag),
                    subtitleFontScale: settings.subtitleFontScale.multiplier,
                    subtitleAlignment: settings.subtitlePosition.assAlignment,
                    subtitleColorBGRHex: settings.subtitleColor.assBGRHex,
                    overlay: overlay
                ) { [weak self] fraction in
                    Task { @MainActor in
                        self?.updateExport(id) { $0.progress = min(max(fraction, 0), 1) }
                    }
                }
                if control.isCancelled {
                    // Finished in the same moment it was cancelled: keep the promise.
                    try? FileManager.default.removeItem(at: burned)
                    throw MoongateError.cancelled
                }
                result = .success(burned)
            } catch {
                result = .failure(control.isCancelled ? MoongateError.cancelled : error)
            }
            exportJobs.removeAll { $0.id == id }
            exportControls[id] = nil
            completion(result)
        }
        return id
    }

    public func cancelExport(id: UUID) {
        guard let control = exportControls[id] else { return }
        control.cancel()
        burnPool.wake(id: id)
    }

    private func updateExport(_ id: UUID, _ change: (inout ExportJob) -> Void) {
        guard let index = exportJobs.firstIndex(where: { $0.id == id }) else { return }
        var job = exportJobs[index]
        change(&job)
        if job != exportJobs[index] { exportJobs[index] = job }
    }

    // MARK: - 流水线

    private func beginRun(id: UUID) -> Bool {
        guard let target = item(id),
              target.stage == .queued,
              target.task == nil,
              !target.control.isCancelled else {
            return false
        }

        let snapshot = ProcessingSnapshot(
            request: target.request,
            mode: target.chineseMode,
            settings: target.settings,
            skipDownload: target.skipDownloadWhenStarted,
            initialFiles: target.resultFiles
        )
        let asr = makeASRRunResources(settings: snapshot.settings)
        if Self.needsFreshLocalASRSource(
            for: snapshot.request,
            initialFiles: snapshot.initialFiles
        ), asr.local == nil {
            update(id) {
                $0.statusText = CoreL10n.text(
                    en: "Recognition on this Mac isn’t on. Turn it on in Settings › Subtitles & Translation, or use the video’s own subtitles.",
                    zhHans: "本机识别还没启用。可以在设置 › 字幕与翻译里启用，或改用视频自带的字幕。",
                    zhHant: "本機辨識尚未開啟。可以在「設定 › 字幕與翻譯」開啟，或改用影片自帶的字幕。"
                )
            }
            return false
        }
        if snapshot.request.subtitleSourcePolicy == .cloudASR, asr.cloud == nil {
            update(id) {
                $0.statusText = CoreL10n.t(L.Ready.cloudASRSetupRequired)
            }
            return false
        }

        let context = RunContext(
            id: id,
            generation: target.generation,
            control: target.control,
            snapshot: snapshot,
            asr: asr,
            resume: target.resumePlan
        )
        notifiedTerminalIDs.remove(id)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runPipelineAndSettle(context)
        }
        update(id) { $0.task = task }
        return true
    }

    private func makeASRRunResources(settings: AppSettings) -> ASRRunResources {
        let local = localASRRunProvider?(settings) ?? localASRGenerator
        let cloud = cloudASRRunProvider?(settings, local) ?? cloudASRGenerator
        let localModelLabel: String?
        if local == nil {
            localModelLabel = nil
        } else if settings.localASRPreciseModeEnabled {
            localModelLabel = "sidecar:local-precise"
        } else {
            let configured = settings.localASRModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            localModelLabel = configured.isEmpty ? "Whisper" : configured
        }
        let configuredCloud = settings.cloudASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cloudModelLabel = cloud == nil || configuredCloud.isEmpty ? nil : configuredCloud
        return ASRRunResources(
            local: local,
            cloud: cloud,
            localModelLabel: localModelLabel,
            cloudModelLabel: cloudModelLabel
        )
    }

    /// Starts one deferred draft and freezes its current request, mode, and settings.
    @discardableResult
    public func start(id: UUID) -> Bool {
        beginRun(id: id)
    }

    /// Starts every deferred draft in queue order. Already-started and terminal items are ignored.
    @discardableResult
    public func startAll() -> Int {
        let ids = items.compactMap { item -> UUID? in
            item.isDeferredDraft ? item.id : nil
        }
        var started = 0
        for id in ids where beginRun(id: id) {
            started += 1
        }
        return started
    }

    /// Runs one immutable configuration snapshot for a queue generation, then settles it.
    private func runPipelineAndSettle(_ context: RunContext) async {
        await self.runPipeline(context)
        // Every end of the run waited for a background playback conversion; one still
        // running here belongs to a cancelled or replaced run. It stops before the cancel
        // shows, so the visible state cannot outrun its ffmpeg either.
        await endBackgroundConversion(context)
        // Nested stage defers ran first; don't expose a terminal cancel
        // until the pool bookkeeping for this run has converged.
        releaseSlot(context.id, generation: context.generation)
        if resumePool[context.id]?.generation == context.generation {
            resumePool.removeValue(forKey: context.id)
        }
        settleRunCancellationIfNeeded(context)
    }

    private func runPipeline(_ context: RunContext) async {
        guard ensureRunActive(context), let info = item(context.id)?.info else { return }
        let id = context.id
        let control = context.control
        let settings = context.settings
        let mode = context.mode
        let request = context.request
        let generation = context.generation

        if let resume = context.resume {
            await prepareResumedRun(resume, context: context)
            guard ensureRunActive(context) else { return }
        }

        // 1. 下载
        var downloadFiles: [URL]
        if context.skipDownload {
            downloadFiles = context.initialFiles
            update(id, generation: generation) {
                $0.overallProgress = QueueProgressEstimator.taskOverallProgress(
                    workPlan: $0.workPlan,
                    currentPhase: .download,
                    phaseProgress: 1,
                    concurrentPhaseProgress: Self.concurrentPhaseProgress(of: $0),
                    previousOverallProgress: $0.overallProgress
                )
                $0.clearProgress()
            }
            // Reprocessing an isolated vN artifact must never call the
            // network engine again just because the requested output format
            // needs conversion. Reuse the normal transcode implementation
            // while holding the same bounded processing slot as downloads.
            if Transcoder.needsProcessing(request.outputFormat) {
                let requestedHDRFallback = request.preferHDR
                do {
                    try await acquireSlot(
                        downloadPool,
                        context: context,
                        waitingText: CoreL10n.t(L.Queue.waitingForDownloadSlot)
                    )
                    defer { releaseSlot(id, generation: generation) }
                    downloadFiles = try await transcodeExistingVideoIfNeeded(
                        downloadFiles,
                        initialFiles: context.initialFiles,
                        request: request,
                        settings: settings,
                        id: id,
                        generation: generation,
                        control: control,
                        sourceIsHDRFallback: requestedHDRFallback
                    )
                } catch {
                    finishPipelineFailure(id: id, generation: generation, error: error)
                    return
                }
            } else {
                // A retry may carry on from a download that was cancelled
                // before its H.265 label was changed.
                await relabelHEVCIfNeeded(downloadFiles, control: control)
                guard ensureRunActive(context) else { return }
                // …or before its 2K/4K playback conversion finished. One that finished in
                // the background before a force quit is taken as it is.
                if item(id)?.isConversionPending == true,
                   !(await adoptFinishedConversionOutput(&downloadFiles, context: context)) {
                    do {
                        try await acquireSlot(
                            downloadPool,
                            context: context,
                            waitingText: CoreL10n.t(L.Queue.waitingForDownloadSlot)
                        )
                        defer { releaseSlot(id, generation: generation) }
                        if convertsPlaybackInBackground(context) {
                            try await startPlaybackConversionIfNeeded(downloadFiles, context: context)
                        } else {
                            downloadFiles = try await convertForPlaybackIfNeeded(
                                downloadFiles, context: context, control: control
                            )
                        }
                    } catch {
                        finishPipelineFailure(id: id, generation: generation, error: error)
                        return
                    }
                }
            }
        } else {
            do {
                try await acquireSlot(
                    downloadPool,
                    context: context,
                    waitingText: CoreL10n.t(L.Queue.waitingForDownloadSlot)
                )
                defer { releaseSlot(id, generation: generation) }
                update(id, generation: generation) {
                    $0.stage = .downloading
                    $0.clearProgress(resetOverall: true)
                    $0.statusText = nil
                    $0.isPostDownloadProcessing = false
                    $0.postDownloadProcessingKind = nil
                    self.applyProgress(&$0, id: id, generation: generation, phase: .download, phaseProgress: nil)
                }
                guard let result = try await downloadPreparingComponents(context) else { return }
                guard ensureRunActive(context) else { return }
                downloadFiles = result.files
                for file in result.files { downloadedBy[file.standardizedFileURL, default: []].insert(id) }
                // A quality/original-format refresh may start with isolated
                // v1 subtitle artifacts. Keep those alongside the freshly
                // downloaded video; otherwise mode == .off would complete
                // and silently drop them from the vN library projection.
                let retainedSubtitleFiles = context.initialFiles.filter(Self.isRetainedAcrossSourceRefresh)
                for subtitle in retainedSubtitleFiles where !downloadFiles.contains(subtitle) {
                    downloadFiles.append(subtitle)
                }
                completeProgressPhase(id, generation: generation, phase: .download)
                update(id, generation: generation) {
                    $0.resultFiles = downloadFiles
                    $0.downloadedVideo = downloadFiles.first {
                        Self.videoExtensions.contains($0.pathExtension.lowercased())
                    }
                    $0.clearProgress()
                }
                if !Transcoder.needsProcessing(request.outputFormat) {
                    await relabelHEVCIfNeeded(downloadFiles, control: control)
                    guard ensureRunActive(context) else { return }
                    if convertsPlaybackInBackground(context) {
                        // Recognising and translating the subtitles start right away; the
                        // steps that read the picture wait for the conversion.
                        try await startPlaybackConversionIfNeeded(downloadFiles, context: context)
                    } else {
                        downloadFiles = try await convertForPlaybackIfNeeded(
                            downloadFiles, context: context, control: control
                        )
                    }
                }
                // Downloads and isolated reprocesses share this path, so a
                // non-original output is converted exactly once in either case.
                let requestedHDRFallback = request.preferHDR
                downloadFiles = try await transcodeExistingVideoIfNeeded(
                    downloadFiles,
                    initialFiles: context.initialFiles,
                    request: request,
                    settings: settings,
                    id: id,
                    generation: generation,
                    control: control,
                    sourceIsHDRFallback: requestedHDRFallback
                )
            } catch {
                finishPipelineFailure(id: id, generation: generation, error: error)
                return
            }
        }

        do {
            downloadFiles = try appendImportedSubtitleFileIfNeeded(
                files: downloadFiles,
                request: request
            )
            downloadFiles = try await prepareLocalASRSourceSubtitleIfNeeded(
                files: downloadFiles,
                request: request,
                id: id,
                generation: generation,
                control: control,
                asr: context.asr
            )
            downloadFiles = try await prepareCloudASRSourceSubtitleIfNeeded(
                files: downloadFiles,
                request: request,
                id: id,
                generation: generation,
                control: control,
                asr: context.asr
            )
            guard ensureRunActive(context) else { return }
        } catch {
            guard runMatches(context) else { return }
            if let required = error as? PaidStageConfirmationRequired {
                await abandonPlaybackConversion(&downloadFiles, context: context)
                guard runMatches(context) else { return }
                settleAwaitingConfirmation(id, generation: generation, stage: required.stage,
                                           files: item(id)?.resultFiles ?? downloadFiles)
                return
            }
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            settlePartial(
                id,
                generation: generation,
                files: item(id)?.resultFiles ?? downloadFiles,
                error: error,
                phase: CoreL10n.text(en: "speech recognition", zhHans: "语音识别", zhHant: "語音識別")
            )
            return
        }

        let shouldResolveSourceOnly = mode == .off
            && (request.primarySubtitleTrack != nil
                || request.importedSubtitleFileURL != nil
                || request.subtitleSourcePolicy == .cloudASR)

        // 完全不处理字幕：直接完成。下载源字幕 SRT 仍要走来源解析和任务详情披露。
        guard mode != .off || shouldResolveSourceOnly else {
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            finishDone(id, generation: generation, files: downloadFiles, statusText: nil)
            return
        }

        // 找翻译源字幕；没有就完成并提示已跳过
        let primarySubtitleTrack = request.primarySubtitleTrack
        let preferredLang = request.effectivePreferredLanguageCode
            ?? primarySubtitleTrack?.languageCode
            ?? request.subtitleLangs.first
            ?? request.autoSubtitleLangs.first
        guard var sourceSubtitle = Self.pickSourceSubtitle(
            from: downloadFiles,
            preferredLang: preferredLang,
            preferredTrack: primarySubtitleTrack,
            excludingTargetTrack: request.platformTargetTrack
        ) else {
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            finishDone(
                id, generation: generation, files: downloadFiles,
                statusText: mode == .burnOriginal
                    ? CoreL10n.t(L.Queue.noSubtitleFileSkippedBurn)
                    : CoreL10n.t(L.Queue.noSubtitleFileSkippedTranslation)
            )
            return
        }

        // 下载后源质量解析：用户选了某语言后，若选中的是平台自动字幕且质量门判定不可用，
        // 在本地识别可用时自动改用 Whisper（语言优先、自动定源）。人工字幕与用户显式选的
        // 本地识别都不过门。质量门只看自动字幕自身可用性（语言/密度/覆盖/乱码），绝不比时序。
        do {
            let resolution = try await resolveSubtitleSourceWithQualityGate(
                pickedSource: sourceSubtitle,
                downloadFiles: &downloadFiles,
                preferredLang: preferredLang,
                primarySubtitleTrack: primarySubtitleTrack,
                request: request,
                info: info,
                id: id,
                generation: generation,
                control: control,
                asr: context.asr
            )
            guard ensureRunActive(context) else { return }
            sourceSubtitle = resolution.selectedFile
            if let note = resolution.note {
                update(id, generation: generation) {
                    $0.resolvedSubtitleSource = resolution.resolved
                    $0.subtitleSourceNote = note
                }
            } else {
                update(id, generation: generation) { $0.resolvedSubtitleSource = resolution.resolved }
            }
        } catch {
            guard runMatches(context) else { return }
            if let required = error as? PaidStageConfirmationRequired {
                // The files the run had before this step: Continue replays the same decision.
                await abandonPlaybackConversion(&downloadFiles, context: context)
                guard runMatches(context) else { return }
                settleAwaitingConfirmation(id, generation: generation, stage: required.stage,
                                           files: item(id)?.resultFiles ?? downloadFiles)
                return
            }
            // 用户取消要如实中止；其余错误（回退 whisper 生成失败）不阻塞，沿用原平台字幕继续翻译。
            if isCancellation(error) || !ensureRunActive(context) {
                return
            }
        }
        // Nothing from here on reads the original video before the steps that wait for
        // the conversion: a conversion that finished meanwhile is taken now.
        applyFinishedPlaybackConversion(&downloadFiles, context: context)

        if shouldResolveSourceOnly {
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            finishDone(id, generation: generation, files: downloadFiles, statusText: nil)
            return
        }

        // 平台字幕（非本地识别）若清洗后出现大量 ~10ms 闪现 cue（YouTube 滚动字幕常见），完成后
        // 温和提示用户：可用本地 Whisper 重跑。不强制上来做选择，只在结果可能不准时给建议。
        if !Self.isLocalASRSubtitle(sourceSubtitle.lastPathComponent) {
            let assessment = SubtitleTimingHealth.assess(subtitleFileURL: sourceSubtitle)
            if assessment.looksUnreliable {
                update(id, generation: generation) { $0.timingWarning = true }
            }
        }

        // 直接烧录模式：跳过翻译，把所选源字幕原样压进视频（无论语言、无需配置翻译服务）。
        if mode == .burnOriginal {
            // The burn reads the picture: it waits for the conversion.
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            guard let video = downloadFiles.first(where: {
                Self.videoExtensions.contains($0.pathExtension.lowercased())
            }) else {
                finishDone(id, generation: generation, files: downloadFiles, statusText: CoreL10n.t(L.Queue.noVideoFileSkippedBurn))
                return
            }
            await burnAndFinish(
                video: video,
                subtitle: { try Self.ensureSRTSubtitle(sourceSubtitle) },
                burningStatusKey: L.Queue.burnOriginalSubtitle,
                doneStatusKey: L.Queue.burnedOriginalSubtitle,
                outputTagKey: L.Queue.subtitleVersionTag,
                request: request,
                settings: settings,
                downloadFiles: downloadFiles,
                context: context
            )
            return
        }

        // 成熟的同语言软字幕：源字幕已与翻译目标语言同一脚本时直接使用，跳过 LLM 翻译。
        // 判定优先用 request 里记录的 lang，回退按所选文件名 ".<lang>.srt/.vtt" 解析。
        let sourceLang = primarySubtitleTrack?.languageCode ?? Self.langCode(of: sourceSubtitle)
        let sourceMatchesTarget = TranslationLanguage.matches(
            source: sourceLang,
            target: settings.translationTargetLanguage
        )
        if sourceMatchesTarget {
            // A finished translation used as it is (a new style, a burn that failed) keeps
            // the lyrics it was checked against, so the new version still names them.
            if let lyricsNote = Self.lyricsReferenceNote(forTranslatedSubtitle: sourceSubtitle) {
                update(id, generation: generation) {
                    $0.lyricsReferenceSource = lyricsNote.source
                    $0.lyricsChangedCueCount = lyricsNote.changedCueCount
                }
            }
            // Both ends below (finishing, or burning) wait for the conversion.
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            // srtOnly：原目标语言字幕即结果；若源是 VTT，先转成 SRT，保持模式语义。
            guard mode == .burnIn else {
                do {
                    let normalized = try Self.ensureSRTSubtitle(sourceSubtitle)
                    var files = downloadFiles
                    if !files.contains(normalized) { files.append(normalized) }
                    finishDone(id, generation: generation, files: files, statusText: CoreL10n.t(L.Queue.sourceTargetSubtitleSkippedTranslation))
                } catch {
                    settlePartial(id, generation: generation, files: downloadFiles, error: error, phase: CoreL10n.t(L.Queue.phaseTranslation))
                }
                return
            }
            // burnIn：直接拿目标语言字幕去烧录；VTT 先转成 SRT。
            guard let video = downloadFiles.first(where: {
                Self.videoExtensions.contains($0.pathExtension.lowercased())
            }) else {
                finishDone(id, generation: generation, files: downloadFiles, statusText: CoreL10n.t(L.Queue.noVideoFileSkippedBurn))
                return
            }
            await burnAndFinish(
                video: video,
                subtitle: { try Self.ensureSRTSubtitle(sourceSubtitle) },
                burningStatusKey: L.Queue.sourceTargetSubtitleBurn,
                doneStatusKey: L.Queue.burnedSourceTargetSubtitle,
                outputTagKey: nil,
                request: request,
                settings: settings,
                downloadFiles: downloadFiles,
                context: context
            )
            return
        }

        // 2a. 视频自带的目标语言人工字幕：按这个任务的选择直接当译文用，不调用翻译服务，
        // 也不算付费步骤。还没选就停在这里等（不影响其他任务）；文件没下载到时照常 AI 翻译。
        var platformTranslation: URL?
        var platformTranslationReused = false
        var platformOutcome = preparePlatformTranslation(
            sourceSubtitle: sourceSubtitle, downloadFiles: downloadFiles, context: context
        )
        if case .waitForChoice = platformOutcome, hasUntakenPlaybackConversion(context) {
            // Converting gave the person time to answer before the task got here. It still
            // does: the task waits for the conversion, then looks at the choice again.
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            platformOutcome = preparePlatformTranslation(
                sourceSubtitle: sourceSubtitle, downloadFiles: downloadFiles, context: context
            )
        }
        switch platformOutcome {
        case .notApplicable:
            break
        case .waitForChoice:
            settleAwaitingSubtitleSourceChoice(id, generation: generation, files: item(id)?.resultFiles ?? downloadFiles)
            return
        case .produced(let translated, let reused):
            platformTranslation = translated
            platformTranslationReused = reused
        case .unavailable(let reason):
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            settlePartial(
                id, generation: generation, files: item(id)?.resultFiles ?? downloadFiles,
                error: MoongateError.translateFailed(reason), phase: CoreL10n.t(L.Queue.phaseTranslation)
            )
            return
        }
        guard ensureRunActive(context) else { return }

        // 2. 翻译
        // A resumed task reuses a translation it already paid for, and asks before paying
        // again. A normal run always gets `.run`.
        var reusedTranslation: URL?
        if platformTranslation == nil {
            switch paidStageDecision(.translation, id: id, generation: generation) {
            case .reuse(let translated):
                reusedTranslation = translated
            case .needsConfirmation:
                await abandonPlaybackConversion(&downloadFiles, context: context)
                guard runMatches(context) else { return }
                settleAwaitingConfirmation(id, generation: generation, stage: .translation,
                                           files: item(id)?.resultFiles ?? downloadFiles)
                return
            case .run:
                break
            }
        }
        #if os(macOS)
        var turns = [Conversation.Turn]()
        if settings.distinguishVoices, reusedTranslation == nil,
           let tool = ComponentLocator.standard.locate(.ffmpeg) {
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            if let media = downloadFiles.first(where: { Self.videoExtensions.contains($0.pathExtension.lowercased()) }) {
                turns = (try? await Conversation.scan(media, ffmpeg: URL(fileURLWithPath: tool.path),
                                                     control: { control.isCancelled })) ?? []
                guard ensureRunActive(context) else { return }
            }
        }
        #endif
        let zhSrt: URL
        if let platformTranslation {
            zhSrt = platformTranslation
        } else if let reusedTranslation {
            zhSrt = reusedTranslation
            let lyricsNote = Self.lyricsReferenceNote(forTranslatedSubtitle: zhSrt)
            update(id, generation: generation) {
                $0.clearProgress()
                if !$0.resultFiles.contains(zhSrt) { $0.resultFiles.append(zhSrt) }
                if let sidecar = Self.subtitleDocumentSidecar(forTranslatedSubtitle: zhSrt),
                   !$0.resultFiles.contains(sidecar) {
                    $0.resultFiles.append(sidecar)
                }
                $0.lyricsReferenceSource = lyricsNote?.source
                $0.lyricsChangedCueCount = lyricsNote?.changedCueCount
            }
        } else {
        // The translator of this run; asked first whether it can take reference lyrics.
        let translator = makeTranslator(settings)
        // 2a. 参考公开歌词（只对识别出来的歌曲）：在占翻译空位之前查，查不到照常翻译。
        // The profile this Mac's recognition planned the source with, when it still is that file.
        let plannedTimingProfile = context.asr.local?.plannedTimingProfile(forSubtitle: sourceSubtitle)
        let lyricsReference = await lookUpLyricsReferenceIfNeeded(
            translator: translator,
            sourceSubtitle: sourceSubtitle,
            info: info,
            settings: settings,
            sourceLanguage: primarySubtitleTrack?.languageCode,
            timingProfile: plannedTimingProfile,
            id: id,
            generation: generation,
            control: control
        )
        guard ensureRunActive(context) else { return }
        do {
            try await acquireSlot(
                translatePool,
                context: context,
                waitingText: CoreL10n.t(L.Queue.waitingForTranslationSlot)
            )
            defer { releaseSlot(id, generation: generation) }
            update(id, generation: generation) {
                $0.stage = .translating
                $0.clearProgress()
                $0.statusText = nil
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
                let configuredModel = $0.settings.translationFollowsDefault
                    ? $0.settings.aiModel
                    : $0.settings.translationModel
                $0.executedModels.translation = configuredModel
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty ? nil : configuredModel
                self.applyProgress(&$0, id: id, generation: generation, phase: .translate, phaseProgress: nil)
            }
            await notePaidStageStarting(.translation, id: id, generation: generation)
            guard ensureRunActive(context) else { return }
            // Recognition can replace "auto" with the actual language. System
            // translation needs the detected pair, just as lyric alignment does.
            var sourceLanguage = primarySubtitleTrack?.languageCode
            let filename = sourceSubtitle.lastPathComponent.lowercased()
            if filename.contains(".local-asr.") || filename.contains(".cloud-asr.") {
                sourceLanguage = LyricsReferenceStage.readingLanguage(sourceLanguage: sourceLanguage, sourceSubtitle: sourceSubtitle)
            }
            var translationContext = settings.makeTranslationContext(sourceLanguage: sourceLanguage)
            translationContext.sourceTimingProfile = plannedTimingProfile?.rawValue
            // How the video spells its names (YOASOBI, Ayase, ikura): the translator unifies the
            // recognized spellings with these and tells the model about them.
            translationContext.videoTitle = info.title
            translationContext.videoChannel = info.uploader
            translationContext.videoDescription = info.description
            let onProgress: @Sendable (Double) -> Void = { [weak self] p in
                Task { @MainActor in
                    self?.update(id, generation: generation) {
                        guard $0.stage == .translating else { return }
                        self?.applyProgress(&$0, id: id, generation: generation, phase: .translate, phaseProgress: p)
                    }
                }
            }
            func translateWithContext() async throws -> URL {
                if let lyricsReference, let aware = translator as? any LyricsReferenceAwareTranslator {
                    return try await aware.translate(
                        srtFile: sourceSubtitle,
                        style: settings.subtitleStyle,
                        context: translationContext,
                        lyricsReference: lyricsReference,
                        control: control,
                        progress: onProgress
                    )
                } else {
                    return try await translator.translate(
                        srtFile: sourceSubtitle,
                        style: settings.subtitleStyle,
                        context: translationContext,
                        control: control,
                        progress: onProgress
                    )
                }
            }
            #if os(macOS)
            zhSrt = try await Conversation.$current.withValue(turns) { try await translateWithContext() }
            #else
            zhSrt = try await translateWithContext()
            #endif
            guard ensureRunActive(context) else { return }
            completeProgressPhase(id, generation: generation, phase: .translate)
            let lyricsNote = lyricsReference == nil ? nil : Self.lyricsReferenceNote(forTranslatedSubtitle: zhSrt)
            update(id, generation: generation) {
                $0.clearProgress()
                $0.translatedSubtitle = zhSrt
                if !$0.resultFiles.contains(zhSrt) { $0.resultFiles.append(zhSrt) }
                if let sidecar = Self.subtitleDocumentSidecar(forTranslatedSubtitle: zhSrt),
                   !$0.resultFiles.contains(sidecar) {
                    $0.resultFiles.append(sidecar)
                }
                $0.lyricsReferenceSource = lyricsNote?.source
                $0.lyricsChangedCueCount = lyricsNote?.changedCueCount
            }
        } catch {
            guard runMatches(context) else { return }
            // Partly done only once the conversion ended, with the files it leaves.
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
            settlePartial(id, generation: generation, files: downloadFiles, error: error, phase: CoreL10n.t(L.Queue.phaseTranslation))
            return
        }
        }
        applyFinishedPlaybackConversion(&downloadFiles, context: context)

        #if os(macOS)
        if !turns.isEmpty { try? Conversation.save(turns, beside: zhSrt) }
        #endif
        // 2b. 画面翻译（开了才做）。这一步怎么失败都不影响任务：视频和字幕照常完成。
        // Reading the picture waits for the conversion: it reads (and caches by) the
        // final file. Without the step the conversion keeps running beside the glosses.
        if settings.screenTextEnabled,
           ScreenTextStage.completedSidecar(forTranslatedSubtitle: zhSrt) == nil {
            guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
        }
        guard await translateScreenTextIfNeeded(
            translatedSubtitle: zhSrt,
            sourceSubtitle: sourceSubtitle,
            sourceLanguage: sourceLang,
            downloadFiles: downloadFiles,
            title: info.title,
            context: context
        ) else { return }

        // 2c. 名词注释（开了才做，和画面翻译互不依赖）。同样怎么失败都不影响任务。
        guard await annotateGlossesIfNeeded(
            translatedSubtitle: zhSrt,
            translationWasReused: reusedTranslation != nil || platformTranslationReused,
            title: info.title,
            context: context
        ) else { return }
        applyFinishedPlaybackConversion(&downloadFiles, context: context)

        // 3. 烧录（仅 burnIn）。Finishing and burning both wait for the conversion.
        guard await joinPlaybackConversion(&downloadFiles, context: context) else { return }
        guard mode == .burnIn else {
            finishDone(id, generation: generation, files: item(id)?.resultFiles ?? downloadFiles, statusText: nil)
            return
        }
        guard let video = downloadFiles.first(where: {
            Self.videoExtensions.contains($0.pathExtension.lowercased())
        }) else {
            finishDone(id, generation: generation, files: item(id)?.resultFiles ?? downloadFiles, statusText: CoreL10n.t(L.Queue.noVideoFileSkippedBurn))
            return
        }

        await burnAndFinish(
            video: video,
            subtitle: { zhSrt },
            burningStatusKey: nil,
            doneStatusKey: nil,
            outputTagKey: nil,
            request: request,
            settings: settings,
            downloadFiles: downloadFiles,
            context: context,
            overlay: settings.screenTextEnabled || settings.glossesEnabled
                ? Self.downloadBurnOverlay(
                    forTranslatedSubtitle: zhSrt,
                    includeScreenText: settings.screenTextEnabled,
                    includeGlosses: settings.glossesEnabled
                )
                : nil
        )
    }

    /// What a download-time burn adds to the picture: the on-screen text this
    /// task just translated and the term glosses it just had checked, each
    /// when the task asked for it and its step finished. Nil when there is
    /// nothing to add, so the burn is exactly what it is without the features.
    nonisolated static func downloadBurnOverlay(
        forTranslatedSubtitle subtitle: URL,
        includeScreenText: Bool = true,
        includeGlosses: Bool = true
    ) -> BurnOverlay? {
        guard let document = ScreenTextDocument.load(
            from: ScreenTextDocument.sidecarURL(forTranslatedSubtitle: subtitle)
        ) else { return nil }
        let screenText = includeScreenText && document.stages.selected.isComplete
        let glosses = includeGlosses && document.stages.glossed.isComplete
        guard screenText || glosses else { return nil }
        let cues = subtitleDocumentSidecar(forTranslatedSubtitle: subtitle)
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap(SubtitleDocument.decode)
            .map(BurnOverlay.cues(of:)) ?? []
        return BurnOverlay.make(document: document, cues: cues, includeScreenText: screenText, includeGlosses: glosses)
    }

    // MARK: 名词注释

    /// Has the names in the translated subtitles picked and looked up, after the
    /// on-screen text step and before anything is burned. Writes the glosses into
    /// `<stem>.<target>.screen.json` (the file the on-screen text step uses; each step
    /// leaves the other's part alone) and adds it to the item's files.
    ///
    /// Like the on-screen text step, nothing here fails the task: whatever goes wrong,
    /// the task goes on and the item keeps a one-line note. Returns false only when the
    /// run was cancelled or replaced. The item stays in the translating stage, and the
    /// requests wait for a translation slot.
    private func annotateGlossesIfNeeded(
        translatedSubtitle: URL,
        translationWasReused: Bool,
        title: String,
        context: RunContext
    ) async -> Bool {
        let settings = context.settings
        guard settings.glossesEnabled else { return true }
        let id = context.id
        let generation = context.generation

        func leave(note: String) {
            update(id, generation: generation) {
                // After whatever the on-screen text step left.
                $0.screenTextNote = Self.statusText($0.screenTextNote, withNote: note)
                if $0.progressPhase == .glosses { $0.clearProgress() }
            }
        }

        // Glosses hang on the wording of the translation. One that was just made anew
        // may write a name differently, so what was checked for the old one is dropped
        // and the step runs again; otherwise the old glosses would quietly go missing.
        if !translationWasReused {
            GlossStage.discardGlosses(forTranslatedSubtitle: translatedSubtitle)
        }
        // Done before, for this very translation (the run was interrupted after it):
        // nothing is asked again.
        if let finished = GlossStage.completedSidecar(forTranslatedSubtitle: translatedSubtitle) {
            update(id, generation: generation) {
                if !$0.resultFiles.contains(finished) { $0.resultFiles.append(finished) }
            }
            return true
        }
        if case .unavailable(let reason) = GlossAvailability.of(settings) {
            leave(note: reason.text)
            return true
        }
        // A run resumed after a force quit whose translation was already written: the
        // glosses may have been asked for (and paid) before the quit. They are not asked
        // for again without the person saying so.
        if let resume = context.resume,
           !resume.paidStagesConfirmed,
           !confirmsScreenTextOnResume,
           translationWasReused,
           Self.translationCostsMoney(settings) {
            leave(note: CoreL10n.t(L.Glosses.noteResumeSkipped))
            return true
        }

        // How much of this phase picking the terms is; looking them up is the rest.
        let pickingShare = 0.3
        let stage = glossStage
        let input = GlossStage.Input(translatedSubtitle: translatedSubtitle, settings: settings, title: title)
        do {
            update(id, generation: generation) {
                $0.stage = .translating
                $0.clearProgress()
                $0.statusText = nil
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
                self.applyProgress(&$0, id: id, generation: generation, phase: .glosses, phaseProgress: nil)
            }
            let output: GlossStage.Output
            do {
                try await acquireSlot(
                    translatePool,
                    context: context,
                    waitingText: CoreL10n.t(L.Queue.waitingForTranslationSlot)
                )
                defer { releaseSlot(id, generation: generation) }
                update(id, generation: generation) { $0.statusText = CoreL10n.t(L.Glosses.statusPicking) }
                output = try await stage.run(input, control: context.control) { [weak self] event in
                    Task { @MainActor in
                        self?.update(id, generation: generation) {
                            guard $0.stage == .translating, $0.progressPhase == .glosses else { return }
                            let fraction: Double
                            switch event {
                            case .picking(let done):
                                $0.statusText = CoreL10n.t(L.Glosses.statusPicking)
                                fraction = done * pickingShare
                            case .verifying(let done):
                                $0.statusText = CoreL10n.t(L.Glosses.statusVerifying)
                                fraction = pickingShare + done * (1 - pickingShare)
                            }
                            self?.applyProgress(
                                &$0, id: id, generation: generation, phase: .glosses, phaseProgress: fraction
                            )
                        }
                    }
                }
            }
            guard ensureRunActive(context) else { return false }
            completeProgressPhase(id, generation: generation, phase: .glosses)
            update(id, generation: generation) {
                $0.clearProgress()
                $0.statusText = nil
                if !$0.resultFiles.contains(output.sidecar) { $0.resultFiles.append(output.sidecar) }
            }
            // Asked and paid for, and nothing to show: say why instead of nothing.
            if output.foundNoSources {
                leave(note: CoreL10n.t(L.Glosses.noteNotFinished, CoreL10n.t(L.Glosses.reasonNoSources)))
            }
            return true
        } catch {
            guard runMatches(context) else { return false }
            if isCancellation(error) || !ensureRunActive(context) { return false }
            update(id, generation: generation) { $0.statusText = nil }
            leave(note: CoreL10n.t(L.Glosses.noteNotFinished, Self.shortReason(of: error)))
            return true
        }
    }

    // MARK: 画面翻译

    /// Reads the text in the picture and has the important ones translated, after the
    /// subtitles are translated and before anything is burned. Writes
    /// `<stem>.<target>.screen.json` beside the translated subtitle and adds it to the
    /// item's files.
    ///
    /// Nothing here fails the task: whatever goes wrong, the task goes on and the item
    /// keeps a one-line note. Returns false only when the run was cancelled or replaced.
    ///
    /// The item stays in the translating stage (a new stage would make older builds
    /// unable to read the job record). Reading the picture waits for its own single
    /// slot; asking the model waits for a translation slot.
    private func translateScreenTextIfNeeded(
        translatedSubtitle: URL,
        sourceSubtitle: URL,
        sourceLanguage: String?,
        downloadFiles: [URL],
        title: String,
        context: RunContext
    ) async -> Bool {
        let settings = context.settings
        guard settings.screenTextEnabled else { return true }
        let id = context.id
        let generation = context.generation

        func leave(note: String) {
            update(id, generation: generation) {
                // After a note the subtitle source step may have left.
                $0.screenTextNote = Self.statusText($0.screenTextNote, withNote: note)
                if $0.progressPhase == .screenText { $0.clearProgress() }
            }
        }

        // Done before (this run was interrupted after it, or the translation is reused):
        // nothing runs again.
        if let finished = ScreenTextStage.completedSidecar(forTranslatedSubtitle: translatedSubtitle) {
            update(id, generation: generation) {
                if !$0.resultFiles.contains(finished) { $0.resultFiles.append(finished) }
            }
            return true
        }
        guard let video = downloadFiles.first(where: {
            Self.videoExtensions.contains($0.pathExtension.lowercased())
        }) else {
            leave(note: CoreL10n.t(L.ScreenText.noteNotFinished, CoreL10n.t(L.ScreenText.reasonNoVideo)))
            return true
        }
        guard ScreenTextStage.canSelect(with: settings) else {
            leave(note: CoreL10n.t(L.ScreenText.noteNotFinished, CoreL10n.t(L.ScreenText.reasonServiceUnsupported)))
            return true
        }
        let stage = screenTextStage
        let input = ScreenTextStage.Input(
            video: video,
            translatedSubtitle: translatedSubtitle,
            sourceSubtitle: sourceSubtitle,
            settings: settings,
            sourceLanguage: sourceLanguage,
            title: title
        )
        // A run resumed after a force quit: the picture was read, so the model may already
        // have been asked (and paid). It is not asked again without the person saying so.
        if let resume = context.resume,
           !resume.paidStagesConfirmed,
           !confirmsScreenTextOnResume,
           Self.translationCostsMoney(settings),
           stage.hasCachedRecognition(input) {
            leave(note: CoreL10n.t(L.ScreenText.noteResumeSkipped))
            return true
        }

        // How much of this phase reading the picture is; asking the model is the rest.
        let recognitionShare = 0.7
        do {
            update(id, generation: generation) {
                $0.stage = .translating
                $0.clearProgress()
                $0.statusText = nil
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
                self.applyProgress(&$0, id: id, generation: generation, phase: .screenText, phaseProgress: nil)
            }
            let recognition: ScreenTextRecognition
            do {
                try await acquireSlot(
                    screenTextPool,
                    context: context,
                    waitingText: CoreL10n.t(L.ScreenText.statusWaiting)
                )
                defer { releaseSlot(id, generation: generation) }
                update(id, generation: generation) { $0.statusText = CoreL10n.t(L.ScreenText.statusRecognising) }
                recognition = try await stage.recognise(input, control: context.control) { [weak self] event in
                    Task { @MainActor in
                        self?.update(id, generation: generation) {
                            guard $0.stage == .translating, $0.progressPhase == .screenText else { return }
                            switch event {
                            case .preparing:
                                // The first reading after an install prepares the system's model,
                                // which can take a minute or more: say so instead of looking stuck.
                                $0.statusText = CoreL10n.t(L.ScreenText.statusPreparing)
                            case .progress(let fraction):
                                $0.statusText = CoreL10n.t(L.ScreenText.statusRecognising)
                                self?.applyProgress(
                                    &$0, id: id, generation: generation, phase: .screenText,
                                    phaseProgress: fraction * recognitionShare
                                )
                            }
                        }
                    }
                }
            }
            guard ensureRunActive(context) else { return false }

            let output: ScreenTextStage.Output
            do {
                try await acquireSlot(
                    translatePool,
                    context: context,
                    waitingText: CoreL10n.t(L.Queue.waitingForTranslationSlot)
                )
                defer { releaseSlot(id, generation: generation) }
                update(id, generation: generation) {
                    $0.statusText = CoreL10n.t(L.ScreenText.statusSelecting)
                    self.applyProgress(
                        &$0, id: id, generation: generation, phase: .screenText, phaseProgress: recognitionShare
                    )
                }
                // The stricter of the task's frozen settings and the person's current answer.
                var selectionInput = input
                if screenshotUploadAllowed?() == false {
                    selectionInput.settings.screenTextJudgement = .textOnly
                }
                output = try await stage.selectAndWrite(recognition, input: selectionInput, control: context.control) {
                    [weak self] fraction in
                    Task { @MainActor in
                        self?.update(id, generation: generation) {
                            guard $0.stage == .translating, $0.progressPhase == .screenText else { return }
                            self?.applyProgress(
                                &$0, id: id, generation: generation, phase: .screenText,
                                phaseProgress: recognitionShare + fraction * (1 - recognitionShare)
                            )
                        }
                    }
                }
            }
            guard ensureRunActive(context) else { return false }
            completeProgressPhase(id, generation: generation, phase: .screenText)
            update(id, generation: generation) {
                $0.clearProgress()
                $0.statusText = nil
                if !$0.resultFiles.contains(output.sidecar) { $0.resultFiles.append(output.sidecar) }
                if output.imagesRejected {
                    $0.screenTextNote = Self.statusText($0.screenTextNote, withNote: CoreL10n.t(L.ScreenText.noteImagesUnsupported))
                }
            }
            return true
        } catch {
            guard runMatches(context) else { return false }
            if isCancellation(error) || !ensureRunActive(context) { return false }
            update(id, generation: generation) { $0.statusText = nil }
            leave(note: CoreL10n.t(L.ScreenText.noteNotFinished, Self.shortReason(of: error)))
            return true
        }
    }

    /// The burn step every burn-in path ends with: wait for a burn slot, show the burning
    /// stage, burn `subtitle` into `video`, put the result first in the item's files and
    /// finish the item. A failure settles the item as partly done, keeping the files it has.
    ///
    /// `subtitle` is resolved after the item shows the burning stage, so a subtitle that
    /// cannot be prepared is reported as a failed burn. The texts are passed as string-table
    /// keys and read where they are shown. `outputTagKey` nil keeps the burner's default
    /// file name.
    private func burnAndFinish(
        video: URL,
        subtitle: () throws -> URL,
        burningStatusKey: String?,
        doneStatusKey: String?,
        outputTagKey: String?,
        request: DownloadRequest,
        settings: AppSettings,
        downloadFiles: [URL],
        context: RunContext,
        overlay: BurnOverlay? = nil
    ) async {
        let id = context.id
        let generation = context.generation
        do {
            try await acquireSlot(
                burnPool,
                context: context,
                waitingText: CoreL10n.t(L.Queue.waitingForBurnSlot)
            )
            defer { releaseSlot(id, generation: generation) }
            update(id, generation: generation) {
                $0.stage = .burning
                $0.clearProgress()
                $0.statusText = burningStatusKey.map { CoreL10n.t($0) }
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
                self.applyProgress(&$0, id: id, generation: generation, phase: .burn, phaseProgress: nil)
            }
            let burnSubtitle = try subtitle()
            let burner = makeBurner()
            let burned = try await burner.burn(
                video: video,
                subtitle: burnSubtitle,
                maxHeight: mediaSettings(settings, outputFormat: request.outputFormat).maxBurnHeight,
                backend: mediaSettings(settings, outputFormat: request.outputFormat).encodeBackend,
                alwaysH264: mediaSettings(settings, outputFormat: request.outputFormat).burnAlwaysH264,
                control: context.control,
                outputTag: outputTagKey.map { CoreL10n.t($0) },
                subtitleFontScale: settings.subtitleFontScale.multiplier,
                subtitleAlignment: settings.subtitlePosition.assAlignment,
                subtitleColorBGRHex: settings.subtitleColor.assBGRHex,
                overlay: overlay
            ) { [weak self] p in
                Task { @MainActor in
                    self?.update(id, generation: generation) {
                        guard $0.stage == .burning else { return }
                        self?.applyProgress(&$0, id: id, generation: generation, phase: .burn, phaseProgress: p)
                    }
                }
            }
            guard ensureRunActive(context) else { return }
            completeProgressPhase(id, generation: generation, phase: .burn)
            update(id, generation: generation) {
                $0.resultFiles.removeAll { $0 == burned }
                $0.resultFiles.insert(burned, at: 0)
            }
            finishDone(id, generation: generation, files: item(id)?.resultFiles ?? downloadFiles, statusText: doneStatusKey.map { CoreL10n.t($0) })
        } catch {
            guard runMatches(context) else { return }
            settlePartial(id, generation: generation, files: item(id)?.resultFiles ?? downloadFiles, error: error, phase: CoreL10n.t(L.Queue.phaseBurn))
        }
    }

    /// Runs output conversion against a file already owned by this queue item.
    /// The caller decides whether it is holding a download slot; both a fresh
    /// download and an isolated vN reprocess use this exact code path so a
    /// format change cannot accidentally download twice or skip conversion.
    private func transcodeExistingVideoIfNeeded(
        _ files: [URL],
        initialFiles: [URL],
        request: DownloadRequest,
        settings: AppSettings,
        id: UUID,
        generation: Int,
        control: TaskControlToken,
        sourceIsHDRFallback: Bool
    ) async throws -> [URL] {
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        guard Transcoder.needsProcessing(request.outputFormat),
              let videoFile = files.first(where: {
                  Self.videoExtensions.contains($0.pathExtension.lowercased())
              }) else {
            return files
        }

        update(id, generation: generation) {
            $0.stage = .downloading
            $0.clearProgress()
            $0.statusText = nil
            $0.isPostDownloadProcessing = true
            $0.postDownloadProcessingKind = .transcoding
            $0.isConversionPending = true
            self.applyProgress(&$0, id: id, generation: generation, phase: .transcode, phaseProgress: nil)
        }
        // Transcoder probes the actual artifact; the HDR preference is only a
        // fallback when probing is unavailable.
        let transcoded = try await Transcoder().transcode(
            inputFile: videoFile,
            format: request.outputFormat,
            sourceVCodec: nil,
            sourceIsHDR: sourceIsHDRFallback,
            backend: mediaSettings(settings, outputFormat: request.outputFormat).encodeBackend,
            control: control
        ) { [weak self] fraction in
            Task { @MainActor in
                guard let self,
                      self.isRunActive(id: id, generation: generation, control: control) else { return }
                self.update(id, generation: generation) {
                    self.applyProgress(&$0, id: id, generation: generation, phase: .transcode, phaseProgress: fraction)
                }
            }
        }
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }

        if transcoded != videoFile, Self.mayRemoveConversionSource(
            videoFile, initialFiles: initialFiles, downloadedVideo: item(id)?.downloadedVideo
        ) {
            try? FileManager.default.removeItem(at: videoFile)
        }
        var resultFiles = files.map { $0 == videoFile ? transcoded : $0 }
        if !resultFiles.contains(transcoded) { resultFiles.append(transcoded) }
        completeProgressPhase(id, generation: generation, phase: .transcode)
        update(id, generation: generation) {
            $0.resultFiles = resultFiles
            $0.isConversionPending = false
            $0.clearProgress()
            $0.statusText = nil
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            // Re-encoding to H.264/H.265 replaces the kept original; an MKV remux
            // keeps its codec, so the note stays.
            if request.outputFormat == .mp4H264 || request.outputFormat == .mp4H265 {
                $0.playbackConversionNote = nil
            }
        }
        return resultFiles
    }

    /// A 2K/4K "Automatic" download in a codec this Mac cannot decode (AV1/VP9)
    /// becomes H.265 through the normal conversion, shown as the usual
    /// "converting" step. The original is replaced only once the conversion has
    /// succeeded; when it fails the original stays and a short note says so.
    /// Only cancellation is thrown.
    private func convertForPlaybackIfNeeded(
        _ files: [URL],
        context: RunContext,
        control: TaskControlToken
    ) async throws -> [URL] {
        let id = context.id
        let generation = context.generation
        let request = context.request
        guard PlaybackConversion.isAutomatic(outputFormat: request.outputFormat, formatID: request.formatID),
              let videoFile = files.first(where: { Self.videoExtensions.contains($0.pathExtension.lowercased()) }),
              // Converting replaces the file: never one this task did not download itself.
              Self.mayRemoveConversionSource(
                  videoFile, initialFiles: context.initialFiles, downloadedVideo: item(id)?.downloadedVideo
              ) else {
            return files
        }
        let shape = await playbackShape(videoFile)
        guard PlaybackConversion.needsConversion(
            outputFormat: request.outputFormat, formatID: request.formatID,
            codec: shape.codec, width: shape.width, height: shape.height,
            hardwareDecodes: playbackHardwareDecodes
        ) else {
            if item(id)?.isConversionPending == true {
                update(id, generation: generation) { $0.isConversionPending = false }
            }
            return files
        }
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        let settings = context.settings
        update(id, generation: generation) {
            $0.workPlan = Self.workPlan(
                for: request, mode: context.mode, settings: settings, convertsForPlayback: true
            )
            $0.stage = .downloading
            $0.clearProgress()
            $0.statusText = nil
            $0.isPostDownloadProcessing = true
            $0.postDownloadProcessingKind = .transcoding
            $0.isConversionPending = true
            $0.playbackConversionNote = nil
            self.applyProgress(&$0, id: id, generation: generation, phase: .transcode, phaseProgress: nil)
        }
        // Lowered while the app draws a video itself, as a background conversion is.
        foregroundPlaybackConversions[id] = control
        if softwarePlaybackActive { control.setBackgroundPriority(true) }
        defer {
            if foregroundPlaybackConversions[id] === control { foregroundPlaybackConversions.removeValue(forKey: id) }
            control.setBackgroundPriority(false)
        }
        let converted: URL
        do {
            converted = try await playbackConverter(
                videoFile,
                mediaSettings(settings, outputFormat: .mp4H265).encodeBackend,
                request.preferHDR,
                control
            ) { [weak self] fraction in
                Task { @MainActor in
                    guard let self,
                          self.isRunActive(id: id, generation: generation, control: control) else { return }
                    self.update(id, generation: generation) {
                        self.applyProgress(&$0, id: id, generation: generation, phase: .transcode, phaseProgress: fraction)
                    }
                }
            }
        } catch {
            guard isRunActive(id: id, generation: generation, control: control), !isCancellation(error) else {
                throw MoongateError.cancelled
            }
            update(id, generation: generation) {
                $0.isConversionPending = false
                $0.clearProgress()
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
                $0.playbackConversionNote = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
            }
            return files
        }
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        if converted != videoFile {
            try? FileManager.default.removeItem(at: videoFile)
        }
        var resultFiles = files.map { $0 == videoFile ? converted : $0 }
        if !resultFiles.contains(converted) { resultFiles.append(converted) }
        completeProgressPhase(id, generation: generation, phase: .transcode)
        update(id, generation: generation) {
            $0.resultFiles = resultFiles
            if $0.downloadedVideo == videoFile { $0.downloadedVideo = converted }
            $0.isConversionPending = false
            $0.clearProgress()
            $0.statusText = nil
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
        }
        return resultFiles
    }

    /// Only a file this task downloaded itself may go after a conversion. One
    /// it was started with can belong to an earlier version of the video.
    public static func mayRemoveConversionSource(_ video: URL, initialFiles: [URL], downloadedVideo: URL?) -> Bool {
        let video = video.standardizedFileURL
        return downloadedVideo?.standardizedFileURL == video
            || !initialFiles.contains { $0.standardizedFileURL == video }
    }

    // MARK: - 下载组件

    /// Downloads with yt-dlp and deno made ready first. A failure that an update can fix
    /// (outdated downloader, missing runtime, missing yt-dlp) updates the components and
    /// downloads once more if anything was actually installed or updated, or if a component's
    /// version differs from the one the failed download used (updated meanwhile). Never loops:
    /// one repair per run, and a repair the fix action asked for counts as that one. Returns
    /// nil when the run was cancelled or replaced meanwhile; waiting for a shared preparation
    /// or repair stops as soon as the run is cancelled, so the item does not hold its slot.
    private func downloadPreparingComponents(_ context: RunContext) async throws -> DownloadResult? {
        let id = context.id
        let generation = context.generation
        try checkDownloadSpace(context)
        var repairUsed = false
        if let components {
            if let pending = pendingComponentRepairs.removeValue(forKey: id) {
                repairUsed = true
                let outcome = await runComponentRepair(pending.repair, components: components, context: context)
                guard ensureRunActive(context), outcome != .cancelled else { return nil }
                // The person asked for it: download once more unless the repair could not have
                // helped. Then keep today's failure and its fix action, without a pointless download.
                guard outcome.allowsRequestedRetry else {
                    let legacy = MoongateError.downloadFailed(pending.reason)
                    if let failure = pending.failure {
                        throw ClassifiedError(failure: failure, legacy: legacy)
                    }
                    throw legacy
                }
            }
            do {
                try await components.prepareForDownload { [weak self] activity in
                    self?.showComponentActivity(activity, context: context)
                }
                clearComponentActivity(id: id, generation: generation)
            } catch {
                clearComponentActivity(id: id, generation: generation)
                guard ensureRunActive(context), !(error is CancellationError) else { return nil }
                let failure = error as? ComponentPreparationFailed ?? ComponentPreparationFailed(reason: "")
                throw ClassifiedError(
                    failure: failure.classified,
                    legacy: .downloadFailed(failure.queueReason)
                )
            }
            guard ensureRunActive(context) else { return nil }
        }
        let downloadedWith = components?.versionStamp ?? [:]
        do {
            return try await engineDownload(context)
        } catch {
            guard !repairUsed,
                  let components,
                  !isCancellation(error),
                  ensureRunActive(context),
                  let repair = DownloadComponentRepair.repair(
                      for: error,
                      ffmpegMissing: { components.isMergingFFmpegMissing() }
                  ),
                  repair.isAutomatic else {
                throw error
            }
            let outcome = await runComponentRepair(repair, components: components, context: context)
            guard ensureRunActive(context), outcome != .cancelled else { return nil }
            let changedMeanwhile = outcome == .unchanged
                && !downloadedWith.isEmpty
                && downloadedWith != components.versionStamp
            guard outcome == .changed || changedMeanwhile else { throw error }
            update(id, generation: generation) {
                $0.clearProgress()
                self.applyProgress(&$0, id: id, generation: generation, phase: .download, phaseProgress: nil)
            }
            return try await engineDownload(context)
        }
    }

    /// Fails the item before anything is fetched when the destination disk is clearly too
    /// small for the chosen tier. Unknown size or unknown free space: no check. The format
    /// and the subtitle source stay exactly as chosen.
    private func checkDownloadSpace(_ context: RunContext) throws {
        guard let item = item(context.id) else { return }
        let estimate = item.info.formats.first(where: { $0.id == context.request.formatID })?.estimatedBytes
        if let shortfall = DownloadSpaceCheck.shortfall(
            estimatedBytes: estimate,
            formatID: context.request.formatID,
            destinationDirectory: context.request.destinationDirectory,
            available: availableCapacity
        ) {
            throw ClassifiedError(
                failure: MoongateCore.Failure(kind: .diskFull, stage: .download),
                legacy: .downloadFailed(DownloadSpaceCheck.message(for: shortfall))
            )
        }
    }

    private func engineDownload(_ context: RunContext) async throws -> DownloadResult {
        let id = context.id
        let generation = context.generation
        return try await engine.download(context.request, control: context.control) { [weak self] p in
            Task { @MainActor in
                self?.applyDownloadProgress(id: id, generation: generation, p)
            }
        }
    }

    private func runComponentRepair(
        _ repair: DownloadComponentRepair,
        components: any DownloadComponentPreparing,
        context: RunContext
    ) async -> ComponentRepairOutcome {
        showComponentActivity(
            ComponentActivity(purpose: .updating, component: nil, fraction: nil),
            context: context
        )
        let outcome = await components.repairOutcome(repair) { [weak self] activity in
            self?.showComponentActivity(activity, context: context)
        }
        clearComponentActivity(id: context.id, generation: context.generation)
        return outcome
    }

    /// Only while the run is still active: a cancelled or replaced run must not overwrite
    /// 「正在取消…」 or a newer attempt with component progress.
    private func showComponentActivity(_ activity: ComponentActivity, context: RunContext) {
        guard ensureRunActive(context) else { return }
        update(context.id, generation: context.generation) {
            $0.componentActivity = activity
            $0.progress = activity.fraction
        }
    }

    private func clearComponentActivity(id: UUID, generation: Int) {
        guard item(id)?.componentActivity != nil else { return }
        update(id, generation: generation) {
            $0.componentActivity = nil
            $0.progress = nil
        }
    }

    /// The fix action of a failed item whose download components the app can fix: retries
    /// it, and the retried run repairs the components first (see `downloadPreparingComponents`).
    /// Returns false when the item cannot be retried or the repair is not the app's to do.
    @discardableResult
    public func retryRepairingComponents(_ id: UUID, repair: DownloadComponentRepair) -> Bool {
        guard components != nil, repair.isAutomatic,
              let current = item(id), case .failed(let reason) = current.stage else { return false }
        pendingComponentRepairs[id] = (repair, reason, current.failure)
        retry(id)
        if item(id)?.task == nil {
            // Not started (for example recognition is not ready): do not leave a stale repair.
            pendingComponentRepairs[id] = nil
        }
        return true
    }

    /// The repair a failed item's fix action should run, or nil when it is not a component
    /// problem. Read from the classified failure only: every component failure the queue
    /// can show is classified where it happens (the yt-dlp boundary, component preparation,
    /// a missing binary), and a failure without one has no component repair.
    public func componentRepair(for id: UUID) -> DownloadComponentRepair? {
        guard let current = item(id), case .failed = current.stage, let failure = current.failure else { return nil }
        return DownloadComponentRepair.repair(for: failure) {
            self.components?.isMergingFFmpegMissing()
                ?? (ComponentLocator.standard.locate(.ffmpeg) == nil)
        }
    }

    /// Makes an H.265 download open in the system player. Nothing is
    /// re-encoded and the file keeps its name. On failure the download stays as
    /// it is: other players open it.
    private func relabelHEVCIfNeeded(_ files: [URL], control: TaskControlToken) async {
        for file in files where await needsHEVCRelabel(file) {
            try? await Transcoder().relabelHEVC(file: file, control: control)
        }
    }

    private func finishPipelineFailure(id: UUID, generation: Int, error: Error) {
        guard let current = item(id), current.generation == generation else { return }
        guard !current.control.isCancelled, current.stage != .cancelling else { return }
        if !isCancellation(error) {
            update(id, generation: generation) {
                $0.stage = .failed(Self.shortReason(of: error))
                $0.failure = error.moongateFailure
                $0.isPaused = false
                $0.clearProgress()
                $0.statusText = CoreL10n.t(L.Queue.failedWithReason, Self.shortReason(of: error))
                $0.needsLogin = Self.loginPrompt(from: error)
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
                $0.task = nil
            }
        }
        clearProgressTracking(id)
    }

    /// 下载进度显示态：进度分数（nil=不确定）+ 是否「处理中」（合并/收尾，显示不确定）。
    public struct DownloadProgressState: Equatable {
        public var progress: Double?
        public var isProcessing: Bool
    }

    /// 由当前显示态 + yt-dlp 上报百分比推导下一显示态（纯函数）。
    /// Engine 层会把 DASH 分流下载聚合成一个整体百分比；这里再做防御，避免任何
    /// 迟到/回落的子进程百分比让用户可见进度倒退。仅过滤 < 0.5 个百分点的高频抖动。
    /// 合并阶段由 [Merger] 行单独触发「处理中」。
    public static func nextDownloadProgressState(_ current: DownloadProgressState, incoming: Double?) -> DownloadProgressState {
        guard let next = incoming else { return current }
        if let old = current.progress, next <= old || abs(next - old) < 0.005 { return current }
        return DownloadProgressState(progress: next, isProcessing: false)
    }

    private func progressPhaseStart(id: UUID, generation: Int, phase: QueueProgressPhase, now: Date) -> Date {
        if let existing = progressPhaseStarts[id],
           existing.generation == generation,
           existing.phase == phase {
            return existing.startedAt
        }
        progressPhaseStarts[id] = (generation, phase, now)
        return now
    }

    private func clearProgressTracking(_ id: UUID) {
        progressPhaseStarts.removeValue(forKey: id)
    }

    func completeProgressPhase(
        _ id: UUID,
        generation: Int,
        phase expectedPhase: QueueProgressPhase,
        now: Date = Date()
    ) {
        guard let existing = progressPhaseStarts[id],
              existing.generation == generation,
              existing.phase == expectedPhase else {
            return
        }
        let duration = max(0.1, now.timeIntervalSince(existing.startedAt))
        progressPhaseStarts.removeValue(forKey: id)
        var samples = phaseDurationSamples[expectedPhase] ?? []
        samples.append(duration)
        if samples.count > 9 {
            samples.removeFirst(samples.count - 9)
        }
        phaseDurationSamples[expectedPhase] = samples
    }

    func applyProgress(
        _ item: inout QueueItem,
        id: UUID,
        generation: Int,
        phase: QueueProgressPhase,
        phaseProgress: Double?,
        speedText: String? = nil,
        etaText: String? = nil,
        now: Date = Date()
    ) {
        let normalized = QueueProgressEstimator.normalizedFraction(phaseProgress)
        let startedAt = progressPhaseStart(id: id, generation: generation, phase: phase, now: now)
        item.progress = normalized
        item.progressPhase = phase
        item.overallProgress = QueueProgressEstimator.taskOverallProgress(
            workPlan: item.workPlan,
            currentPhase: phase,
            phaseProgress: normalized,
            concurrentPhaseProgress: Self.concurrentPhaseProgress(of: item),
            previousOverallProgress: item.overallProgress
        )
        item.speedText = speedText
        let remaining = QueueProgressEstimator.estimatedRemainingSeconds(
            elapsedSeconds: max(0, now.timeIntervalSince(startedAt)),
            phaseProgress: normalized,
            sourceEtaSeconds: QueueProgressEstimator.parseEtaSeconds(etaText)
        )
        item.remainingSeconds = remaining?.seconds
        item.remainingIsApproximate = remaining?.isApproximate ?? false
        item.isEstimatingRemaining = remaining == nil && normalized != 1 && !item.isPaused
    }

    /// yt-dlp 的速度文本以大于 0 的数字开头（如 "1.2MiB/s"）才算有数据；"0.00B/s" 和 "Unknown B/s" 不算。
    public static func reportsDataTransfer(speedText: String?) -> Bool {
        guard let speedText else { return false }
        let number = speedText.drop(while: \.isWhitespace).prefix { $0.isNumber || $0 == "." }
        return (Double(number) ?? 0) > 0
    }

    /// 下载进度上报：转 0...1（processing 阶段进度不确定，置 nil）。
    /// 节流：进度变化 < 1% 时不写 items，避免高频 objectWillChange 在长队列时拖累 UI。
    private func applyDownloadProgress(id: UUID, generation: Int, _ p: DownloadProgress) {
        update(id, generation: generation) {
            // 进入烧录/翻译后不再被迟到的下载回调覆盖
            guard $0.stage == .downloading else { return }
            switch p.phase {
            case .downloading:
                let newValue = p.percent.map { min(max($0 / 100, 0), 1) }
                let isProcessing = $0.isPostDownloadProcessing && $0.postDownloadProcessingKind == .generic
                let nextState = Self.nextDownloadProgressState(
                    DownloadProgressState(progress: $0.progress, isProcessing: isProcessing), incoming: newValue)
                self.applyProgress(
                    &$0,
                    id: id,
                    generation: generation,
                    phase: .download,
                    phaseProgress: nextState.progress,
                    speedText: p.speedText,
                    etaText: p.etaText
                )
                if Self.reportsDataTransfer(speedText: p.speedText) { $0.transferTicks &+= 1 }
                $0.isPostDownloadProcessing = nextState.isProcessing
                $0.postDownloadProcessingKind = nextState.isProcessing ? .generic : nil
            case .preparing:
                self.applyProgress(&$0, id: id, generation: generation, phase: .download, phaseProgress: nil)
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
            case .finished:
                self.applyProgress(&$0, id: id, generation: generation, phase: .download, phaseProgress: 1)
                $0.clearProgress()
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
            case .processing:
                // 下载 100% 后的合并/转码：进度不确定，标记为「处理中」避免像卡死。
                self.applyProgress(&$0, id: id, generation: generation, phase: .download, phaseProgress: nil)
                $0.isPostDownloadProcessing = true
                $0.postDownloadProcessingKind = .generic
                $0.statusText = p.detail
            }
        }
    }

    /// 部分成功：下载产物已落盘 → .done + 失败说明（可重试字幕处理）；否则视为 .failed。
    /// 取消（MoongateError.cancelled / Task 取消）→ .cancelled，保留已下产物。
    private func settlePartial(_ id: UUID, generation: Int, files: [URL], error: Error, phase: String) {
        guard let current = item(id), current.generation == generation else { return }
        guard !current.control.isCancelled, current.stage != .cancelling else { return }
        guard !isCancellation(error) else { return }
        let reason = Self.shortReason(of: error)
        if !files.isEmpty {
            update(id, generation: generation) {
                $0.stage = .done
                $0.failure = nil
                $0.isPaused = false
                $0.completeProgress()
                $0.partialFailure = true
                $0.statusText = Self.statusText(
                    CoreL10n.t(L.Queue.partialSubtitleFailed, phase, reason),
                    withNote: $0.playbackConversionNote
                )
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
                $0.task = nil
            }
            clearProgressTracking(id)
        } else {
            update(id, generation: generation) {
                $0.stage = .failed(reason)
                $0.failure = error.moongateFailure
                $0.isPaused = false
                $0.clearProgress()
                $0.statusText = CoreL10n.t(L.Queue.failedWithReason, reason)
                $0.needsLogin = Self.loginPrompt(from: error)
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
                $0.task = nil
            }
            clearProgressTracking(id)
        }
    }

    private func finishDone(_ id: UUID, generation: Int, files: [URL], statusText: String?) {
        guard let current = item(id), current.generation == generation else { return }
        guard !current.control.isCancelled, current.stage != .cancelling else { return }
        update(id, generation: generation) {
            $0.stage = .done
            $0.isPaused = false
            $0.completeProgress()
            $0.partialFailure = false
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            $0.resultFiles = files.isEmpty ? $0.resultFiles : files
            $0.statusText = Self.statusText(
                Self.statusText(statusText, withNote: $0.playbackConversionNote),
                withNote: $0.screenTextNote
            )
            $0.task = nil
        }
        clearProgressTracking(id)
    }

    /// The finished item's status line with the on-screen text note after it. Without a
    /// note (the feature is off, or all went well) the status is exactly what it was.
    public nonisolated static func statusText(_ status: String?, withNote note: String?) -> String? {
        guard let note, !note.isEmpty else { return status }
        guard let status, !status.isEmpty else { return note }
        return status + " · " + note
    }

    // MARK: - 单项控制

    @discardableResult
    public func pause(_ id: UUID) -> Bool {
        guard let target = item(id),
              Self.isOpen(target.stage),
              target.stage != .cancelling,
              !target.isPaused else { return false }
        guard target.control.pause() else { return false }
        // 让出占用的下载/压制槽位给其它任务；恢复时重新排队领取。
        // 翻译请求不是本地可挂起进程，暂停后仍可能有分块请求在飞行中，不能释放翻译并发位。
        // 画面识别在进程内跑，只在下一帧的检查点停；最后一个检查点之后它会带着“已让位”
        // 的登记走进下一步，恢复时再领回的槽位就没人还了。它和翻译一样暂停时不让位。
        if let holding = holdingPool[id], holding.generation == target.generation {
            if holding.pool !== translatePool, holding.pool !== screenTextPool {
                holdingPool.removeValue(forKey: id)
                holding.pool.release()
                resumePool[id] = holding
            }
        }
        // A playback conversion behind the steps in front gives up its slot too.
        pauseConversionLane(id, generation: target.generation)
        update(id) {
            $0.isPaused = true
            $0.resumeSlotWaitGeneration = nil
        }
        return true
    }

    @discardableResult
    public func resume(_ id: UUID) -> Bool {
        if item(id)?.awaitingPaidConfirmation != nil {
            return continueAfterConfirmation(id)
        }
        guard let target = item(id), target.stage != .cancelling, target.isPaused else { return false }
        guard let parked = resumePool.removeValue(forKey: id),
              parked.generation == target.generation else {
            // 没让过位（翻译阶段 / 排队中暂停）：直接恢复，acquire 循环或 gate 会接着走。
            guard target.control.resume() else { return false }
            update(id) {
                $0.isPaused = false
                $0.resumeSlotWaitGeneration = nil
            }
            // The steps in front go on now; a background conversion once it has its slot.
            resumeConversionLane(id, generation: target.generation)
            return true
        }
        // 让过位的：先重新领到槽位再 SIGCONT，避免恢复瞬间超出并发上限。
        guard target.control.isPaused else { return false }
        let control = target.control
        let generation = target.generation
        update(id, generation: generation) {
            $0.isPaused = false
            $0.resumeSlotWaitGeneration = generation
            $0.statusText = CoreL10n.t(L.Queue.waitingSlotResume)
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await parked.pool.acquire(id: id, control: control, respectPause: false)
                guard self.isRunActive(id: id, generation: generation, control: control) else {
                    parked.pool.release()
                    return
                }
                if !self.handOverResumedSlot(id, generation: generation, pool: parked.pool) {
                    self.holdingPool[id] = (generation, parked.pool)
                }
                self.update(id, generation: generation) {
                    $0.resumeSlotWaitGeneration = nil
                    if $0.statusText == CoreL10n.t(L.Queue.waitingSlotResume) { $0.statusText = nil }
                }
                control.resume()
                self.publishWorkingConversionForTaskBadge(id: id)
            } catch {
                // 等槽期间被取消：流水线任务自会收敛，这里不动状态。
            }
        }
        resumeConversionLane(id, generation: generation)
        return true
    }

    public func cancel(_ id: UUID) {
        guard let target = item(id), Self.isOpen(target.stage), target.stage != .cancelling else { return }
        if target.stage == .queued, target.task == nil {
            target.control.cancel()
            finishCancelled(id: id, generation: target.generation)
            return
        }
        update(id, generation: target.generation) {
            $0.stage = .cancelling
            $0.isPaused = false
            $0.resumeSlotWaitGeneration = nil
            $0.stageSlotWait = nil
            $0.clearProgress()
            $0.statusText = CoreL10n.text(
                en: "Cancelling…", zhHans: "正在取消…", zhHant: "正在取消…"
            )
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            $0.componentActivity = nil
        }
        resumePool.removeValue(forKey: id)
        conversionResumePool.removeValue(forKey: id)
        clearProgressTracking(id)
        // The token reaches a background conversion's own token too.
        target.control.cancel()
        target.task?.cancel()
        backgroundConversions[id]?.task?.cancel()
        // 还在排队等槽位的，唤出来让 acquire 循环抛出取消。
        wakeFromAllPools(id)
    }

    public func remove(_ id: UUID) {
        guard let target = item(id) else { return }
        guard target.stage != .cancelling else { return }
        if Self.isOpen(target.stage) {
            cancel(id)
            return
        }
        resumePool.removeValue(forKey: id)
        conversionResumePool.removeValue(forKey: id)
        clearProgressTracking(id)
        target.control.cancel()
        target.task?.cancel()
        backgroundConversions[id]?.task?.cancel()
        wakeFromAllPools(id)
        notifiedTerminalIDs.remove(id)
        items.removeAll { $0.id == id }
    }

    /// 重试：保留已下载产物则跳过下载，仅重跑字幕处理；无产物则整条重跑。
    /// 登录成功后调用：重试所有因该站点需要登录而失败的队列项。
    /// site 为 nil 时重试所有登录类失败项（登录窗不总能回传站点）。
    public func retryFailedNeedingLogin(site: String?) {
        loginRetrySignal &+= 1
        let targets = items.filter { item in
            guard case .failed = item.stage, let prompt = item.needsLogin else { return false }
            guard let site else { return true }
            return prompt.site.caseInsensitiveCompare(site) == .orderedSame
        }
        for target in targets {
            retry(target.id)
        }
    }

    public func retry(_ id: UUID) {
        guard let old = item(id), !Self.isOpen(old.stage) else { return }
        // Asking again for a task that waits before a paid stage is the person's Continue.
        if old.awaitingPaidConfirmation != nil {
            continueAfterConfirmation(id)
            return
        }
        // 旧 control 若仍登记着进程，确保释放；清掉旧代际的槽位记账。
        resumePool.removeValue(forKey: id)
        conversionResumePool.removeValue(forKey: id)
        clearProgressTracking(id)
        old.control.cancel()
        old.task?.cancel()
        wakeFromAllPools(id)

        let hasVideo = old.resultFiles.contains {
            Self.videoExtensions.contains($0.pathExtension.lowercased())
        }
        // Converting replaces or removes the source, so a file another task
        // delivered as its own result must not be converted here.
        let sourceIsShared = old.isConversionPending && old.resultFiles.contains {
            !(downloadedBy[$0.standardizedFileURL] ?? []).subtracting([id]).isEmpty
        }
        let canResumeConversion = old.isConversionPending && !sourceIsShared && old.resultFiles.contains {
            Self.videoExtensions.contains($0.pathExtension.lowercased())
                && FileManager.default.fileExists(atPath: $0.path)
        }
        let skipDownload = canResumeConversion
            || (hasVideo && old.chineseMode != .off && !sourceIsShared)
        let refreshedSettings = retrySettingsRefresher?(old.settings) ?? old.settings
        let newControl = TaskControlToken()
        update(id) {
            $0.settings = refreshedSettings
            $0.control = newControl
            $0.generation += 1
            $0.stage = .queued
            $0.isPaused = false
            $0.clearProgress(resetOverall: true)
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            $0.partialFailure = false
            $0.needsLogin = nil
            $0.failure = nil
            // Kept files keep their recognized subtitle, so the model that made it is
            // still the one to name; a fresh run recognizes again and names its own.
            $0.inheritedTranscriptionModel = skipDownload
                ? (old.executedModels.transcription ?? old.inheritedTranscriptionModel)
                : nil
            $0.executedModels = .init()
            $0.cloudRecognitionSubtitle = nil
            $0.translatedSubtitle = nil
            $0.screenTextNote = nil
            $0.awaitingSubtitleSourceChoice = false
            $0.usedPlatformTranslation = false
            $0.lyricsReferenceSource = nil
            $0.lyricsChangedCueCount = nil
            // The kept original stays when the video is kept: only a fresh download
            // or a new conversion attempt (which clears it as it starts) replaces it.
            if !skipDownload {
                $0.playbackConversionNote = nil
            }
            $0.paidStagesStarted = []
            $0.resumePlan = nil
            $0.statusText = skipDownload ? nil : CoreL10n.t(L.Queue.retryDownloadAndProcess)
            if !skipDownload {
                $0.resultFiles = []
                $0.downloadedVideo = nil
                $0.conversionOutput = nil
            }
            $0.backgroundConversionProgress = nil
            // Kept while waiting, so cancelling before the conversion starts
            // does not lose it.
            $0.isConversionPending = canResumeConversion
            $0.skipDownloadWhenStarted = skipDownload
            $0.task = nil
        }
        _ = beginRun(id: id)
    }

    public func retryWithLocalASR(_ id: UUID) {
        guard let old = item(id),
              !Self.isOpen(old.stage),
              localASRGenerator != nil else { return }
        let request = Self.localASRRetryRequest(for: old.request)
        let retryMode: ChineseSubtitleMode = .burnIn
        let hasVideo = old.resultFiles.contains {
            Self.videoExtensions.contains($0.pathExtension.lowercased())
        }
        guard hasVideo else { return }

        resumePool.removeValue(forKey: id)
        conversionResumePool.removeValue(forKey: id)
        clearProgressTracking(id)
        old.control.cancel()
        old.task?.cancel()
        wakeFromAllPools(id)

        let refreshedSettings = retrySettingsRefresher?(old.settings) ?? old.settings
        let newControl = TaskControlToken()
        update(id) {
            $0.request = request
            $0.chineseMode = retryMode
            $0.settings = refreshedSettings
            $0.progressPlan = Self.progressPlan(for: request, mode: retryMode)
            $0.workPlan = Self.workPlan(for: request, mode: retryMode)
            if refreshedSettings.screenTextEnabled || refreshedSettings.glossesEnabled {
                $0.workPlan = Self.workPlan(for: request, mode: retryMode, settings: refreshedSettings)
            }
            $0.control = newControl
            $0.generation += 1
            $0.stage = .queued
            $0.isPaused = false
            $0.clearProgress(resetOverall: true)
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            $0.partialFailure = false
            $0.needsLogin = nil
            $0.timingWarning = false
            $0.executedModels = .init()
            $0.inheritedTranscriptionModel = nil
            $0.cloudRecognitionSubtitle = nil
            $0.translatedSubtitle = nil
            $0.screenTextNote = nil
            $0.awaitingSubtitleSourceChoice = false
            $0.usedPlatformTranslation = false
            $0.lyricsReferenceSource = nil
            $0.lyricsChangedCueCount = nil
            // The same video is recognized again, so its kept original stays.
            $0.paidStagesStarted = []
            $0.resumePlan = nil
            $0.awaitingPaidConfirmation = nil
            $0.statusText = nil
            $0.skipDownloadWhenStarted = true
            $0.task = nil
        }
        _ = beginRun(id: id)
    }

    private static func localASRRetryRequest(for request: DownloadRequest) -> DownloadRequest {
        let source = request.requestedSubtitleTracks.first(where: { $0.sourceKind != .localASR })
            ?? request.primarySubtitleTrack
            ?? request.requestedSubtitleTracks.first
        let languageCode = source?.languageCode.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let inferredLanguageCode = request.preferredTitle
            .flatMap { SubtitleLanguageRecommender.inferredLocalASRLanguageCode(title: $0) }
        let localASRLanguageCode = languageCode.isEmpty ? (inferredLanguageCode ?? "auto") : languageCode
        let localASRTrack = SubtitleChoice(
            languageCode: localASRLanguageCode,
            label: source?.label ?? CoreL10n.t(L.Ready.localASRAutoDetectLabel),
            sourceKind: .localASR,
            provider: "whisper.cpp",
            variant: "local"
        )
        return DownloadRequest(
            url: request.url,
            videoID: request.videoID,
            formatID: request.formatID,
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [localASRTrack],
            primarySubtitleTrackID: localASRTrack.id,
            preferredSubtitleLanguageCode: localASRTrack.languageCode,
            sourceLanguageIntent: localASRLanguageCode == "auto" ? .automatic : .language(localASRLanguageCode),
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: request.destinationDirectory,
            preferredTitle: request.preferredTitle,
            preferHDR: request.preferHDR,
            outputFormat: request.outputFormat
        )
    }

    private static func localASRPromptMetadata(info: VideoInfo) -> ASRPromptMetadata {
        ASRPromptMetadata(
            title: info.title,
            channel: info.uploader
        )
    }

    /// 一次移除所有已到终态（done/failed/cancelled）的项。
    public func clearFinished() {
        let finishedIDs = items.filter { !Self.isOpen($0.stage) }.map(\.id)
        notifiedTerminalIDs.subtract(Set(finishedIDs))
        items.removeAll { !Self.isOpen($0.stage) }
    }

    // MARK: - 强退后续跑（M4b S5）

    /// Whether a resumed run may start a stage that calls a paid service.
    private enum PaidStageDecision {
        /// A normal run, a confirmed resume, or a stage that costs nothing.
        case run
        /// The interrupted run already paid for this result and it is still on disk.
        case reuse(URL)
        /// A resumed run, not confirmed, about to pay again: ask first.
        case needsConfirmation
    }

    /// Asks whether the writer an earlier app process left behind still runs. Tests inject it.
    public var writerIsRunning: (ProcessIdentity) -> Bool = { $0.isRunning }
    /// Sends a signal to that writer and its child processes. Tests inject it.
    public var signalOrphanedWriter: @Sendable (ProcessIdentity, Int32) -> Void = { writer, signal in
        PipelineRunner.signalOrphanedWriterTree(writer, signal)
    }
    /// How often a resumed run looks again whether that writer has stopped.
    public var orphanedWriterPollNanoseconds: UInt64 = 500_000_000
    /// How long that writer gets to stop on its own (yt-dlp keeps its `.part` on an
    /// interrupt) before it is killed, like a cancel does.
    public var orphanedWriterKillAfterNanoseconds: UInt64 = 3_000_000_000

    private func paidStageDecision(_ stage: JobRecord.PaidStage, id: UUID, generation: Int) -> PaidStageDecision {
        guard let current = item(id), current.generation == generation,
              let plan = current.resumePlan else { return .run }
        let paidFor = stage == .cloudRecognition ? current.cloudRecognitionSubtitle : current.translatedSubtitle
        if let paidFor, FileManager.default.fileExists(atPath: paidFor.path) { return .reuse(paidFor) }
        if plan.paidStagesConfirmed { return .run }
        // Never started before the force quit: the person's consent from the start holds.
        guard plan.paidStagesStartedBefore.contains(stage) else { return .run }
        if stage == .translation, !Self.translationCostsMoney(current.settings) { return .run }
        return .needsConfirmation
    }

    /// Notes that a paid stage starts now and waits until `jobs.json` says so, before the
    /// service is called. A force quit after this point is seen at the next launch as a
    /// paid stage that may already have cost money, so the resumed task asks first.
    private func notePaidStageStarting(_ stage: JobRecord.PaidStage, id: UUID, generation: Int) async {
        guard item(id)?.generation == generation else { return }
        if item(id)?.paidStagesStarted.contains(stage) != true {
            update(id, generation: generation) { $0.paidStagesStarted.insert(stage) }
        }
        await jobRecorder?.flush()
    }

    /// Apple Translation (and an on-device planner) cost nothing; an LLM service does.
    public nonisolated static func translationCostsMoney(_ settings: AppSettings) -> Bool {
        if settings.usesOnDeviceSubtitlePipeline { return false }
        if settings.effectiveTranslationConfig.engine.requiresCloudConfiguration { return true }
        return settings.smartTranslationPromptsEnabled
            && settings.effectiveSummaryConfig.engine.requiresCloudConfiguration
    }

    /// Before a resumed run starts any writer: stop the writer an earlier app process left
    /// behind (it may still write the same `.part`, or sit paused for good: a paused task's
    /// processes are stopped and nobody would ever continue them), then remove the
    /// half-written conversion files next to the video. Local recognition, translation and
    /// burning never leave a half-written file in the folder (they write elsewhere and move
    /// or write atomically), so there is nothing of theirs to remove.
    ///
    /// The orphan is the very process the lock named (same pid, start time and executable),
    /// so no other process is signalled. Nothing it was doing is worth waiting for: this
    /// app no longer reads its output.
    private func prepareResumedRun(_ plan: PipelineResumePlan, context: RunContext) async {
        let orphans = ([plan.orphanedWriter].compactMap { $0 } + plan.otherOrphanedWriters).filter(writerIsRunning)
        if !orphans.isEmpty {
            let waiting = CoreL10n.text(
                en: "Waiting for this task’s unfinished earlier run to stop…",
                zhHans: "正在等这个任务上次没做完的处理停下…",
                zhHant: "正在等這個任務上次沒做完的處理停下…"
            )
            update(context.id, generation: context.generation) { $0.statusText = waiting }
            await stopOrphanedWriters(orphans, context: context)
            update(context.id, generation: context.generation) {
                if $0.statusText == waiting { $0.statusText = nil }
            }
        }
        guard ensureRunActive(context) else { return }
        for video in context.initialFiles where Self.videoExtensions.contains(video.pathExtension.lowercased()) {
            Self.removeHalfWrittenConversions(of: video)
        }
    }

    /// Continue (a paused orphan cannot react otherwise), interrupt, and end the process
    /// tree if it is still there after `orphanedWriterKillAfterNanoseconds`. Returns once it
    /// is gone or the run was cancelled.
    private func stopOrphanedWriters(_ writers: [ProcessIdentity], context: RunContext) async {
        let signal = signalOrphanedWriter
        await Task.detached {
            for writer in writers {
                signal(writer, SIGCONT)
                signal(writer, SIGINT)
            }
        }.value
        let start = DispatchTime.now().uptimeNanoseconds
        var forced = false
        while ensureRunActive(context) {
            let running = writers.filter(writerIsRunning)
            if running.isEmpty { break }
            if !forced, DispatchTime.now().uptimeNanoseconds - start >= orphanedWriterKillAfterNanoseconds {
                forced = true
                // Still the same processes: `writerIsRunning` compares pid, start time and path.
                await Task.detached { for writer in running { signal(writer, SIGKILL) } }.value
            }
            try? await Task.sleep(nanoseconds: orphanedWriterPollNanoseconds)
        }
    }

    /// SIGCONT and SIGKILL go to the whole tree (yt-dlp's ffmpeg was stopped with it);
    /// SIGINT goes to the writer alone so it can clean up after its children itself.
    nonisolated static func signalOrphanedWriterTree(_ writer: ProcessIdentity, _ signal: Int32) {
        guard writer.pid > 0, writer.isRunning else { return }
        #if os(Windows)
        TaskControlToken.signalTree(writer.pid, signal)
        #else
        if signal == SIGINT {
            kill(writer.pid, signal)
        } else {
            TaskControlToken.signalTree(writer.pid, signal)
        }
        #endif
    }

    /// The temporary outputs of `Transcoder` (`<name>.transcoding.<id>.<ext>`) beside `video`.
    nonisolated static func removeHalfWrittenConversions(of video: URL, fileManager: FileManager = .default) {
        let folder = video.deletingLastPathComponent()
        let prefix = video.deletingPathExtension().lastPathComponent + ".transcoding."
        guard let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix(prefix) {
            try? fileManager.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// A resumed task stops right before a paid stage. It shows one line and Continue
    /// (`resume(_:)`), and keeps its job record so it asks again after another restart.
    private func settleAwaitingConfirmation(
        _ id: UUID,
        generation: Int,
        stage: JobRecord.PaidStage,
        files: [URL]
    ) {
        guard let current = item(id), current.generation == generation else { return }
        guard !current.control.isCancelled, current.stage != .cancelling else { return }
        let reason = Self.awaitingConfirmationReason(for: stage)
        update(id, generation: generation) {
            $0.stage = .failed(reason)
            $0.failure = MoongateCore.Failure(kind: .other, stage: stage == .translation ? .translate : .transcribe)
            $0.awaitingPaidConfirmation = stage
            $0.isPaused = false
            $0.clearProgress()
            $0.statusText = reason
            $0.needsLogin = nil
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            if !files.isEmpty { $0.resultFiles = files }
            $0.task = nil
        }
        clearProgressTracking(id)
    }

    public nonisolated static func awaitingConfirmationReason(for stage: JobRecord.PaidStage) -> String {
        switch stage {
        case .translation:
            return CoreL10n.text(
                en: "The last translation didn’t finish. Continuing calls the translation service again, which may cost money.",
                zhHans: "上次翻译没做完。继续会再调用一次翻译服务，可能收费。",
                zhHant: "上次翻譯沒做完。繼續會再呼叫一次翻譯服務，可能收費。"
            )
        case .cloudRecognition:
            return CoreL10n.text(
                en: "The last cloud recognition didn’t finish. Continuing uploads the audio again, which may cost money.",
                zhHans: "上次云端识别没做完。继续会重新上传声音，可能收费。",
                zhHant: "上次雲端辨識沒做完。繼續會重新上傳聲音，可能收費。"
            )
        }
    }

    // MARK: - 视频自带的目标语言字幕

    /// What the translation step does with the video's own target-language subtitle.
    private enum PlatformTranslationOutcome {
        /// No such subtitle, the task translates with AI, or it fell back to AI (with a note).
        case notApplicable
        /// The person has not chosen yet: the task waits for them.
        case waitForChoice
        /// The translation is this file. `reused`: it was already there, word for word.
        case produced(URL, reused: Bool)
        /// The platform file is unusable and the task may not pay for an AI translation.
        case unavailable(String)
    }

    /// Turns the downloaded platform subtitle into this task's translation, named like an
    /// AI translation (`<source stem>.<target>.srt`) so the library treats it as one, with
    /// the subtitle document beside it. The source subtitle stays the task's source.
    private func preparePlatformTranslation(
        sourceSubtitle: URL,
        downloadFiles: [URL],
        context: RunContext
    ) -> PlatformTranslationOutcome {
        let id = context.id
        let generation = context.generation
        // The choice is read from the live task: the person may answer while it downloads.
        guard context.mode.requiresTranslation,
              let live = item(id), live.generation == generation,
              let track = live.request.platformTargetTrack,
              let use = live.request.platformTargetUse,
              use != .ai else { return .notApplicable }
        let settings = context.settings
        let languageName = PlatformTargetSubtitle.languageName(for: settings.translationTargetLanguage)

        func fallBack(missing: Bool) -> PlatformTranslationOutcome {
            guard live.request.platformTargetAllowsAIFallback else {
                return .unavailable(CoreL10n.t(
                    missing ? L.PlatformSubtitles.noteMissingNoFallback : L.PlatformSubtitles.noteWrongScriptNoFallback,
                    languageName
                ))
            }
            let note = CoreL10n.t(
                missing ? L.PlatformSubtitles.noteMissingUsedAI : L.PlatformSubtitles.noteWrongScriptUsedAI,
                languageName
            )
            update(id, generation: generation) {
                $0.screenTextNote = Self.statusText($0.screenTextNote, withNote: note)
                // Nothing left to ask: the AI translation is the only way on.
                if $0.request.platformTargetUse == .ask { $0.request = $0.request.withPlatformTargetUse(.ai) }
            }
            return .notApplicable
        }

        guard let file = Self.platformTargetSubtitleFile(in: downloadFiles, track: track, excluding: sourceSubtitle),
              let raw = try? String(contentsOf: file, encoding: .utf8) else {
            return fallBack(missing: true)
        }
        let targetCues = cleanCues(parseSubtitleCues(raw, fileName: file.lastPathComponent))
        guard !targetCues.isEmpty else { return fallBack(missing: true) }
        if PlatformTargetSubtitle.needsScriptCheck(rawLanguageCode: track.languageCode) {
            let expected: ChineseScript = TranslationLanguage.normalizedScript(settings.translationTargetLanguage) == "zh-Hant"
                ? .traditional : .simplified
            guard ChineseScript.of(targetCues.map(\.text).joined(separator: "\n")) == expected else {
                return fallBack(missing: false)
            }
        }
        if use == .ask { return .waitForChoice }

        let sourceCues = (try? String(contentsOf: sourceSubtitle, encoding: .utf8))
            .map { cleanCues(parseSubtitleCues($0, fileName: sourceSubtitle.lastPathComponent)) } ?? []
        let pairing = PlatformTranslationPairing.pair(source: sourceCues, target: targetCues)
        let paired = pairing.passesGate
        if settings.subtitleStyle == .bilingual, !paired {
            let note = CoreL10n.t(L.PlatformSubtitles.notePairingFailed, languageName)
            update(id, generation: generation) { $0.screenTextNote = Self.statusText($0.screenTextNote, withNote: note) }
        }
        var output = pairing.cues
        for index in output.indices {
            let translated = pairing.translatedLines[index]
            let original = paired ? pairing.cues[index].text : ""
            switch settings.subtitleStyle {
            case .bilingual:
                output[index].text = original.isEmpty ? translated : translated + "\n" + original
            case .chineseOnly:
                output[index].text = translated
            }
        }
        let name = sourceSubtitle.lastPathComponent
        let lowered = name.lowercased()
        let stem = lowered.hasSuffix(".srt") || lowered.hasSuffix(".vtt") ? String(name.dropLast(4)) : name
        let outputURL = sourceSubtitle.deletingLastPathComponent()
            .appendingPathComponent(stem + TranslationLanguage.translatedSubtitleFileSuffix(for: settings.translationTargetLanguage))
        let text = serializeSRT(output)
        let reused = (try? String(contentsOf: outputURL, encoding: .utf8)) == text
        if !reused {
            do {
                try text.write(to: outputURL, atomically: true, encoding: .utf8)
            } catch {
                return fallBack(missing: true)
            }
        }
        let documentCues = paired
            ? pairing.cues
            : pairing.cues.map { SubtitleCue(index: $0.index, start: $0.start, end: $0.end, text: "") }
        if !reused || Self.subtitleDocumentSidecar(forTranslatedSubtitle: outputURL) == nil {
            ConfiguredTranslator.writeSubtitleDocumentSidecar(
                cues: documentCues,
                translatedLines: pairing.translatedLines.map { (text: $0, usedSourceFallback: false) },
                style: settings.subtitleStyle,
                targetLanguage: TranslationLanguage.normalizedScript(settings.translationTargetLanguage),
                besideTranslatedSubtitle: outputURL
            )
        }
        update(id, generation: generation) {
            $0.stage = .translating
            $0.statusText = nil
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            $0.usedPlatformTranslation = true
            $0.executedModels.translation = PlatformTargetSubtitle.executedLabel
            if !$0.resultFiles.contains(outputURL) { $0.resultFiles.append(outputURL) }
            if let sidecar = Self.subtitleDocumentSidecar(forTranslatedSubtitle: outputURL),
               !$0.resultFiles.contains(sidecar) {
                $0.resultFiles.append(sidecar)
            }
        }
        completeProgressPhase(id, generation: generation, phase: .translate)
        update(id, generation: generation) { $0.clearProgress() }
        return .produced(outputURL, reused: reused)
    }

    /// The downloaded file of the platform target track: a subtitle named `….<code>.srt`
    /// (or `.vtt`), never the source, a recognised subtitle or a translation.
    nonisolated static func platformTargetSubtitleFile(in files: [URL], track: SubtitleChoice, excluding source: URL) -> URL? {
        let code = track.languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let candidates = files.filter { file in
            let name = file.lastPathComponent
            return ["srt", "vtt"].contains(file.pathExtension.lowercased())
                && file.standardizedFileURL != source.standardizedFileURL
                && !TranslationLanguage.isTranslatedSubtitleFileName(name)
                && !isLocalASRSubtitle(name) && !isCloudASRSubtitle(name) && !isImportedSubtitle(name)
                && langCode(of: file) == code
                && FileManager.default.fileExists(atPath: file.path)
        }
        return candidates.first { $0.pathExtension.lowercased() == "srt" } ?? candidates.first
    }

    /// The task stops before translating until the person says which subtitle to use. It
    /// is listed as needing attention and keeps its job record (see `JobRecord.recordedStage`).
    private func settleAwaitingSubtitleSourceChoice(_ id: UUID, generation: Int, files: [URL]) {
        guard let current = item(id), current.generation == generation else { return }
        guard !current.control.isCancelled, current.stage != .cancelling else { return }
        let reason = CoreL10n.t(L.PlatformSubtitles.waitingForChoice)
        update(id, generation: generation) {
            $0.stage = .failed(reason)
            $0.failure = MoongateCore.Failure(kind: .other, stage: .translate)
            $0.awaitingSubtitleSourceChoice = true
            $0.isPaused = false
            $0.clearProgress()
            $0.statusText = reason
            $0.needsLogin = nil
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            if !files.isEmpty { $0.resultFiles = files }
            $0.task = nil
        }
        clearProgressTracking(id)
    }

    /// The person chose what to do with the video's own target-language subtitle. A task
    /// still downloading reads the choice when it gets to translating; one that is waiting
    /// for it carries on from the files it has. Returns false when there is nothing to choose.
    @discardableResult
    public func choosePlatformTargetSubtitle(_ id: UUID, use: PlatformTargetSubtitleUse) -> Bool {
        guard use != .ask, let old = item(id), old.request.platformTargetTrack != nil else { return false }
        let request = old.request.withPlatformTargetUse(use)
        guard old.awaitingSubtitleSourceChoice, case .failed = old.stage else {
            guard Self.isOpen(old.stage), old.stage != .cancelling else { return false }
            update(id) { $0.request = request }
            return true
        }
        let hasVideo = old.resultFiles.contains {
            Self.videoExtensions.contains($0.pathExtension.lowercased())
                && FileManager.default.fileExists(atPath: $0.path)
        }
        let refreshedSettings = retrySettingsRefresher?(old.settings) ?? old.settings
        let newControl = TaskControlToken()
        // It finishes later and is announced then.
        notifiedTerminalIDs.remove(id)
        update(id) {
            $0.request = request
            $0.settings = refreshedSettings
            $0.control = newControl
            $0.generation += 1
            $0.stage = .queued
            $0.isPaused = false
            $0.clearProgress(resetOverall: true)
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            $0.needsLogin = nil
            $0.failure = nil
            $0.statusText = nil
            $0.screenTextNote = nil
            $0.awaitingSubtitleSourceChoice = false
            $0.skipDownloadWhenStarted = hasVideo
            $0.task = nil
        }
        return beginRun(id: id)
    }

    /// The person said Continue: the resumed task runs on and may pay again. Files it
    /// already has are reused, and results it already paid for are not paid for twice.
    @discardableResult
    public func continueAfterConfirmation(_ id: UUID) -> Bool {
        guard let old = item(id), old.awaitingPaidConfirmation != nil, case .failed = old.stage else { return false }
        let refreshedSettings = retrySettingsRefresher?(old.settings) ?? old.settings
        let hasVideo = old.resultFiles.contains {
            Self.videoExtensions.contains($0.pathExtension.lowercased())
                && FileManager.default.fileExists(atPath: $0.path)
        }
        let newControl = TaskControlToken()
        update(id) {
            $0.settings = refreshedSettings
            $0.control = newControl
            $0.generation += 1
            $0.stage = .queued
            $0.isPaused = false
            $0.clearProgress(resetOverall: true)
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            $0.needsLogin = nil
            $0.failure = nil
            $0.statusText = nil
            $0.screenTextNote = nil
            $0.awaitingSubtitleSourceChoice = false
            $0.usedPlatformTranslation = false
            $0.lyricsReferenceSource = nil
            $0.lyricsChangedCueCount = nil
            // A kept video keeps its note; without one the task downloads again.
            if !hasVideo {
                $0.playbackConversionNote = nil
            }
            $0.awaitingPaidConfirmation = nil
            $0.resumePlan = PipelineResumePlan(
                paidStagesConfirmed: true,
                orphanedWriter: nil,
                paidStagesStartedBefore: $0.resumePlan?.paidStagesStartedBefore ?? $0.paidStagesStarted
            )
            $0.skipDownloadWhenStarted = hasVideo
            $0.task = nil
        }
        return beginRun(id: id)
    }

    /// Puts a task from `jobs.json` back into the queue after a force quit, a crash or a
    /// power loss, under its own queue, item and version ids.
    ///
    /// - Without its video on disk the task downloads again into the same folder with the
    ///   same request, so yt-dlp picks the same output name and continues its `.part`
    ///   (it skips a file that is already complete). A link the record could not keep
    ///   whole is not replayed: false.
    /// - With its video, nothing is downloaded: an unfinished conversion converts again
    ///   from the kept source, local recognition and burning run again, and Apple
    ///   Translation runs on its own.
    /// - Cloud recognition and an LLM translation reuse a result the task already paid
    ///   for; otherwise the task stops before them and waits for Continue.
    ///
    /// Returns false when the record cannot be resumed (the caller marks the item
    /// interrupted, as before job records existed).
    @discardableResult
    public func resume(record: JobRecord, writerLock: JobWriterLock? = nil) -> Bool {
        guard item(record.id) == nil else { return false }
        if let writerLock, writerLock.ownerIsAnotherRunningApp { return false }
        guard let runSettings = record.runSettings else { return false }
        let fileManager = FileManager.default
        func existing(_ path: String?) -> URL? {
            guard let path, fileManager.fileExists(atPath: path) else { return nil }
            return URL(fileURLWithPath: path)
        }
        let files = record.artifacts.compactMap { existing($0.path) }
        let hasVideo = files.contains { Self.videoExtensions.contains($0.pathExtension.lowercased()) }
        if !hasVideo {
            // Only the download can bring the video back, and only from the whole link.
            guard record.kind == .download, record.sourceURLIsReplayable, !record.request.url.isEmpty else {
                return false
            }
        }
        let settings = retrySettingsRefresher?(runSettings) ?? runSettings
        let request = record.request.downloadRequest
        let mode = record.subtitleMode
        let info = record.info.videoInfo
        var resumed = QueueItem(
            id: record.id,
            libraryItemID: record.libraryItemID,
            libraryVersionID: record.libraryVersionID,
            title: record.title,
            thumbnailURL: info.thumbnailURL,
            info: info,
            request: request,
            chineseMode: mode,
            settings: settings,
            stage: .queued,
            progress: nil,
            overallProgress: nil,
            speedText: nil,
            remainingSeconds: nil,
            progressPhase: nil,
            progressPlan: Self.progressPlan(for: request, mode: mode),
            workPlan: Self.workPlan(for: request, mode: mode, settings: settings),
            statusText: nil,
            resultFiles: hasVideo ? files : [],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: hasVideo
        )
        resumed.downloadedVideo = hasVideo ? existing(record.downloadedVideo) : nil
        resumed.isConversionPending = hasVideo && record.isConversionPending
        // A background conversion that finished before the quit, not yet taken.
        resumed.conversionOutput = resumed.isConversionPending ? existing(record.conversionOutput) : nil
        // The kept original is still on disk only when the video is; a fresh download
        // converts again and sets the note itself.
        if hasVideo, record.playbackConversionKeptOriginal == true {
            resumed.playbackConversionNote = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
        }
        resumed.cloudRecognitionSubtitle = existing(record.cloudRecognitionSubtitle)
        resumed.translatedSubtitle = existing(record.translatedSubtitle)
        resumed.executedModels = record.executedModels
        resumed.inheritedTranscriptionModel = hasVideo ? record.inheritedTranscriptionModel : nil
        resumed.declinesLyricsReference = record.declinesLyricsReference == true
        // Kept on the item, so a task killed again before its paid stage still asks.
        let startedBefore = Set(record.paidStagesStarted)
        resumed.paidStagesStarted = startedBefore
        // Every writer the earlier process left running: the conversion and recognition
        // may both have been running then.
        let orphanedWriters = writerLock?.orphanedWriters ?? []
        resumed.resumePlan = PipelineResumePlan(
            paidStagesConfirmed: false,
            orphanedWriter: orphanedWriters.first,
            paidStagesStartedBefore: startedBefore,
            otherOrphanedWriters: Array(orphanedWriters.dropFirst())
        )
        if let video = resumed.downloadedVideo {
            downloadedBy[video.standardizedFileURL, default: []].insert(record.id)
        }
        items.append(resumed)
        if record.stage == .awaitingConfirmation, let stage = record.awaitingConfirmation {
            // It already stopped before a paid stage: ask again, run nothing.
            settleAwaitingConfirmation(record.id, generation: resumed.generation, stage: stage, files: resumed.resultFiles)
            return true
        }
        if record.isAwaitingSubtitleSourceChoice {
            // It already stopped to ask which subtitle to use: ask again, run nothing. The
            // answer carries on from the files it kept (`choosePlatformTargetSubtitle`).
            // It was announced when it stopped, so launching says nothing about it.
            notifiedTerminalIDs.insert(record.id)
            settleAwaitingSubtitleSourceChoice(record.id, generation: resumed.generation, files: resumed.resultFiles)
            return true
        }
        if beginRun(id: record.id), record.isPaused {
            _ = pause(record.id)
        }
        return true
    }

    // MARK: - 工具

    private func index(of id: UUID) -> Int? {
        items.firstIndex { $0.id == id }
    }

    func item(_ id: UUID) -> QueueItem? {
        guard let i = index(of: id) else { return nil }
        return items[i]
    }

    /// 按 id 定位并就地修改；项已被移除时安全跳过。
    private func update(_ id: UUID, _ mutate: (inout QueueItem) -> Void) {
        guard let i = index(of: id) else { return }
        mutate(&items[i])
        notifyQueueCompletionIfNeeded()
    }

    /// 代际校验版：仅当当前 generation 与捕获值一致时才写回，作废重试后的陈旧回调。
    func update(_ id: UUID, generation: Int, _ mutate: (inout QueueItem) -> Void) {
        guard let i = index(of: id), items[i].generation == generation else { return }
        mutate(&items[i])
        notifyQueueCompletionIfNeeded()
    }

    private func notifyQueueCompletionIfNeeded() {
        guard let completionNotifier else { return }
        let openItems = items.filter { Self.isOpen($0.stage) }
        guard openItems.isEmpty else { return }
        let terminalItems = items.filter { !Self.isOpen($0.stage) && !notifiedTerminalIDs.contains($0.id) }
        guard !terminalItems.isEmpty else { return }

        notifiedTerminalIDs.formUnion(terminalItems.map(\.id))
        let completedItems = terminalItems.filter {
            if case .done = $0.stage { return true }
            return false
        }
        // A task waiting for the person to pick its subtitles is announced too: with
        // "ask" as the default, an unattended add would otherwise stall in silence.
        let waitingItems = terminalItems.filter {
            if case .failed = $0.stage { return $0.awaitingSubtitleSourceChoice }
            return false
        }
        guard !completedItems.isEmpty || !waitingItems.isEmpty else { return }
        let shownItems = completedItems.isEmpty ? waitingItems : completedItems

        let failedCount = terminalItems.filter {
            if case .failed = $0.stage { return !$0.awaitingSubtitleSourceChoice }
            return false
        }.count
        let cancelledCount = terminalItems.filter { $0.stage == .cancelled }.count
        completionNotifier.queueDidComplete(QueueCompletionNotification(
            completedCount: completedItems.count,
            partialFailureCount: completedItems.filter(\.partialFailure).count,
            failedCount: failedCount,
            cancelledCount: cancelledCount,
            titles: shownItems.map(\.title),
            libraryItemIDs: shownItems.map(\.libraryItemID),
            coverURL: shownItems.first?.thumbnailURL,
            waitingForChoiceCount: waitingItems.count
        ))
    }

    func isCancellation(_ error: Error) -> Bool {
        if case MoongateError.cancelled = error { return true }
        return error is CancellationError
    }

    struct SubtitleSourceResolution {
        let selectedFile: URL
        let resolved: ResolvedSubtitleSource
        /// User-facing note for the disclosure area; nil when nothing noteworthy happened.
        let note: String?
    }

    /// Post-download source resolution. Manual subtitles and an explicit local-ASR pick pass
    /// through untouched. A platform auto-caption is run through `PlatformSubtitleQualityGate`
    /// (intrinsic usability only — never timing): if unusable and a local-ASR generator is
    /// available, Whisper is generated and used; if unusable but local ASR is unavailable, the
    /// auto-caption is kept (non-blocking) and the reasons are recorded so the UI can offer the
    /// "enable local recognition" entry point.
    private func resolveSubtitleSourceWithQualityGate(
        pickedSource: URL,
        downloadFiles: inout [URL],
        preferredLang: String?,
        primarySubtitleTrack: SubtitleChoice?,
        request: DownloadRequest,
        info: VideoInfo,
        id: UUID,
        generation: Int,
        control: TaskControlToken,
        asr: ASRRunResources
    ) async throws -> SubtitleSourceResolution {
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        let language = preferredLang ?? Self.langCode(of: pickedSource) ?? ""
        let pickedIsLocalASR = Self.isLocalASRSubtitle(pickedSource.lastPathComponent)
        let pickedIsCloudASR = Self.isCloudASRSubtitle(pickedSource.lastPathComponent)
        let pickedIsAuto: Bool
        if pickedIsCloudASR || pickedIsLocalASR {
            pickedIsAuto = false
        } else if let primarySubtitleTrack {
            pickedIsAuto = primarySubtitleTrack.sourceKind == .platformAuto
        } else {
            pickedIsAuto = pickedSource.pathExtension.lowercased() == "vtt"
        }
        let videoDurationSeconds = PlatformSubtitleQualityGate.parseDurationSeconds(info.durationText)
        func candidate(
            kind: SubtitleSourceKind,
            fileURL: URL?,
            displayName: String? = nil,
            provider: String? = nil
        ) -> SubtitleSourceCandidate {
            SubtitleSourceCandidate(
                id: "\(kind.rawValue):\(language):\(fileURL?.path ?? "missing")",
                kind: kind,
                languageCode: language.isEmpty ? "auto" : language,
                displayName: displayName ?? fileURL?.lastPathComponent ?? kind.rawValue,
                fileURL: fileURL,
                isGenerated: kind == .localASR || kind == .cloudASR || kind == .platformAuto,
                provider: provider
            )
        }
        func resolverResult(candidates: [SubtitleSourceCandidate]) -> ResolvedSubtitleSource? {
            SubtitleSourceResolver.resolve(SubtitleResolutionRequest(
                languageIntent: request.sourceLanguageIntent,
                sourcePolicy: request.subtitleSourcePolicy,
                candidates: candidates,
                videoDurationSeconds: videoDurationSeconds
            ))
        }
        func resolvedSource(
            selectedFile: URL,
            selectedKind: SubtitleSourceKind,
            candidates: [SubtitleSourceCandidate],
            fallbackReasons: [PlatformSubtitleQualityGate.Reason] = []
        ) -> ResolvedSubtitleSource {
            guard let resolved = resolverResult(candidates: candidates) else {
                return ResolvedSubtitleSource(
                    languageCode: language,
                    selectedFile: selectedFile,
                    selectedKind: selectedKind,
                    fallbackReasons: fallbackReasons)
            }
            return ResolvedSubtitleSource(
                languageCode: resolved.languageCode,
                selectedFile: selectedFile,
                selectedKind: selectedKind,
                qualityVerdict: resolved.qualityVerdict,
                sourceQualityVerdict: resolved.sourceQualityVerdict,
                usedLocalASRFallback: selectedKind == .localASR && pickedIsAuto,
                fallbackReasons: fallbackReasons,
                candidateReports: resolved.candidateReports)
        }

        // Manual subtitle or explicit local-ASR pick → no gate.
        if pickedIsLocalASR {
            return SubtitleSourceResolution(
                selectedFile: pickedSource,
                resolved: resolvedSource(
                    selectedFile: pickedSource,
                    selectedKind: .localASR,
                    candidates: [
                        candidate(
                            kind: .localASR,
                            fileURL: pickedSource,
                            displayName: primarySubtitleTrack?.label,
                            provider: "whisper.cpp")
                    ]),
                note: nil)
        }
        if pickedIsCloudASR {
            return SubtitleSourceResolution(
                selectedFile: pickedSource,
                resolved: resolvedSource(
                    selectedFile: pickedSource,
                    selectedKind: .cloudASR,
                    candidates: [
                        candidate(
                            kind: .cloudASR,
                            fileURL: pickedSource,
                            displayName: primarySubtitleTrack?.label,
                            provider: "OpenAI-compatible")
                    ]),
                note: nil)
        }
        guard pickedIsAuto else {
            // Manual / official subtitle: trusted, no gate.
            let kind = primarySubtitleTrack?.sourceKind ?? .manual
            return SubtitleSourceResolution(
                selectedFile: pickedSource,
                resolved: resolvedSource(
                    selectedFile: pickedSource,
                    selectedKind: kind,
                    candidates: [
                        candidate(kind: kind, fileURL: pickedSource, displayName: primarySubtitleTrack?.label)
                    ]),
                note: nil)
        }

        // Platform auto-caption: assess intrinsic usability ONCE via the unified decision engine.
        // No separate gate + scorer double-run, and no "门(布尔) || 评分器(枚举)" 双裁决 OR —
        // the engine's gate verdict is the sole authority for "should we generate Whisper".
        let platformCandidate = candidate(
            kind: .platformAuto,
            fileURL: pickedSource,
            displayName: primarySubtitleTrack?.label,
            provider: primarySubtitleTrack?.provider
        )
        let platformAssessment = SubtitleSourceDecisionEngine.assess(
            candidate: platformCandidate,
            requestedSourceLanguageCode: preferredLang,
            videoDurationSeconds: videoDurationSeconds
        )
        let generatorUnavailableNote = platformAssessment.gateUsable && platformAssessment.verdict >= .usable
            ? CoreL10n.t(L.Queue.subtitleSourceCompareLocalASRUnavailable)
            : CoreL10n.t(L.Queue.subtitleSourceLowQualityEnableLocalASR)
        switch SubtitleSourceDecisionEngine.generationPlan(
            policy: request.subtitleSourcePolicy,
            platform: platformAssessment,
            localASRAvailable: asr.local != nil,
            cloudASRAvailable: asr.cloud != nil
        ) {
        case .none:
            return SubtitleSourceResolution(
                selectedFile: pickedSource,
                resolved: resolvedSource(
                    selectedFile: pickedSource,
                    selectedKind: .platformAuto,
                    candidates: [platformCandidate]),
                note: nil)
        case .keepPlatformRecordReasons(let reasons):
            // Policy wanted local ASR but no generator is configured: keep the auto-caption
            // (non-blocking) and record reasons for the UI.
            return SubtitleSourceResolution(
                selectedFile: pickedSource,
                resolved: resolvedSource(
                    selectedFile: pickedSource,
                    selectedKind: .platformAuto,
                    candidates: [platformCandidate],
                    fallbackReasons: reasons),
                note: generatorUnavailableNote)
        case .generateLocalASRThenChoose:
            break
        }

        // Engine planned local ASR generation. Need a generator and a downloaded video file.
        guard let localASRGenerator = asr.local,
              let videoFile = downloadFiles.first(where: {
                  Self.videoExtensions.contains($0.pathExtension.lowercased())
              }) else {
            return SubtitleSourceResolution(
                selectedFile: pickedSource,
                resolved: resolvedSource(
                    selectedFile: pickedSource,
                    selectedKind: .platformAuto,
                    candidates: [platformCandidate],
                    fallbackReasons: platformAssessment.gateReasons),
                note: generatorUnavailableNote)
        }

        // Generate Whisper for this language and let the resolver compare it with the platform source.
        update(id, generation: generation) {
            $0.stage = .downloading
            $0.clearProgress()
            $0.statusText = nil
            $0.isPostDownloadProcessing = true
            $0.postDownloadProcessingKind = .generic
            self.applyProgress(&$0, id: id, generation: generation, phase: .audioExtract, phaseProgress: nil)
        }
        let generated = try await localASRGenerator.generateSourceSubtitle(
            videoFile: videoFile,
            languageCode: language.isEmpty ? "auto" : language,
            promptMetadata: Self.localASRPromptMetadata(info: info),
            control: control
        ) { [weak self] progress in
            Task { @MainActor in
                guard let self, self.item(id)?.generation == generation else { return }
                self.applyASRProgress(id: id, generation: generation, progress)
            }
        }
        let sourceSRT = generated.url
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        update(id, generation: generation) {
            $0.executedModels.transcription = asr.localModelLabel
        }
        completeProgressPhase(id, generation: generation, phase: .audioExtract)
        completeProgressPhase(id, generation: generation, phase: .speechRecognition)
        completeProgressPhase(id, generation: generation, phase: .subtitleSegment)
        if !downloadFiles.contains(sourceSRT) { downloadFiles.append(sourceSRT) }

        // B3 弱语言云端救场（opt-in）：本地 whisper 对 sung 中/粤/韩有转写硬上限。若本地结果质量较低，
        // 且用户已配置并同意云端识别（cloudASRGenerator != nil 已隐含 cloudASREnabled && consentAccepted），
        // 则用云端重识别取代本地源。绝不自动上传——没配置/没同意就保持本地结果。
        var finalSourceSRT = sourceSRT
        var finalConfidence = generated.confidence
        var usedCloudEscalation = false
        let generatedLocalCandidate = candidate(kind: .localASR, fileURL: sourceSRT, provider: "whisper.cpp")
        let generatedLocalAssessment = SubtitleSourceDecisionEngine.assess(
            candidate: generatedLocalCandidate,
            requestedSourceLanguageCode: preferredLang,
            videoDurationSeconds: videoDurationSeconds
        )
        if SubtitleSourceDecisionEngine.shouldEscalateGeneratedLocalASR(
            policy: request.subtitleSourcePolicy,
            localAssessment: generatedLocalAssessment,
            localASRConfidenceIsLowQuality: generated.confidence?.isLowQuality == true,
            cloudASRAvailable: asr.cloud != nil) {
            // A resumed task reuses the cloud result it paid for, and asks before paying again.
            let escalatedURL: URL?
            switch paidStageDecision(.cloudRecognition, id: id, generation: generation) {
            case .reuse(let recognized):
                escalatedURL = recognized
            case .needsConfirmation:
                throw PaidStageConfirmationRequired(stage: .cloudRecognition)
            case .run:
                await notePaidStageStarting(.cloudRecognition, id: id, generation: generation)
                guard isRunActive(id: id, generation: generation, control: control) else {
                    throw MoongateError.cancelled
                }
                escalatedURL = (try? await generateCloudASRSourceSubtitle(
                    videoFile: videoFile,
                    languageCode: language.isEmpty ? "auto" : language,
                    promptMetadata: Self.localASRPromptMetadata(info: info),
                    control: control,
                    asr: asr
                ))?.url
            }
            if let cloudURL = escalatedURL {
                finalSourceSRT = cloudURL
                finalConfidence = nil
                usedCloudEscalation = true
                if !downloadFiles.contains(cloudURL) { downloadFiles.append(cloudURL) }
                update(id, generation: generation) {
                    $0.cloudRecognitionSubtitle = cloudURL
                    if let local = asr.localModelLabel, let cloud = asr.cloudModelLabel {
                        $0.executedModels.transcription = "\(local) → \(cloud)"
                    } else {
                        $0.executedModels.transcription = asr.cloudModelLabel
                    }
                }
            }
        }
        // 云端识别可能耗时数秒；与本地路径(1636)一致,await 后重查 generation,避免取消后仍按陈旧结果继续。
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }

        let snapshot = downloadFiles
        update(id, generation: generation) {
            $0.resultFiles = snapshot
            $0.clearProgress()
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
        }
        if usedCloudEscalation {
            // 云端救场成功：直接用云端源，附诚实来源说明。
            return SubtitleSourceResolution(
                selectedFile: finalSourceSRT,
                resolved: resolvedSource(
                    selectedFile: finalSourceSRT,
                    selectedKind: .cloudASR,
                    candidates: [candidate(kind: .cloudASR, fileURL: finalSourceSRT, provider: "OpenAI-compatible")],
                    fallbackReasons: platformAssessment.gateReasons),
                note: CoreL10n.text(
                    en: "Recognition on this Mac didn’t do well, so the cloud recognition you turned on was used instead.",
                    zhHans: "本机识别效果不好，已改用你开启的云端识别。",
                    zhHant: "本機辨識效果不好，已改用你開啟的雲端辨識。"))
        }
        let resolved = resolverResult(candidates: [
            platformCandidate,
            generatedLocalCandidate
        ])
        let selectedKind = resolved?.selectedKind ?? .localASR
        let selectedFile = selectedKind == .localASR ? finalSourceSRT : pickedSource
        return SubtitleSourceResolution(
            selectedFile: selectedFile,
            resolved: ResolvedSubtitleSource(
                languageCode: resolved?.languageCode ?? language,
                selectedFile: selectedFile,
                selectedKind: selectedKind,
                qualityVerdict: resolved?.qualityVerdict,
                sourceQualityVerdict: resolved?.sourceQualityVerdict,
                usedLocalASRFallback: selectedKind == .localASR,
                fallbackReasons: platformAssessment.gateReasons,
                candidateReports: resolved?.candidateReports ?? []),
            note: selectedKind == .localASR
                ? Self.localASRSourceNote(fallbackReasons: platformAssessment.gateReasons, confidence: finalConfidence)
                : nil)
    }

    /// Maps gate reasons to the user-facing fallback note.
    private static func fallbackNote(for reasons: [PlatformSubtitleQualityGate.Reason]) -> String {
        if reasons.contains(.languageMismatch) { return CoreL10n.t(L.Queue.subtitleSourceFallbackLanguageMismatch) }
        if reasons.contains(.garbledOrRepetitive) { return CoreL10n.t(L.Queue.subtitleSourceFallbackGarbled) }
        if reasons.contains(.lowCoverage) { return CoreL10n.t(L.Queue.subtitleSourceFallbackCoverage) }
        if reasons.contains(.tooFewCues) { return CoreL10n.t(L.Queue.subtitleSourceFallbackFewCues) }
        return CoreL10n.t(L.Queue.subtitleSourceFallbackGeneric)
    }

    /// Note for a freshly generated local-ASR source: the platform-fallback reason (if any) plus an
    /// honest "recognition quality is low" caveat when the transcript is pervasively low-confidence.
    private static func localASRSourceNote(
        fallbackReasons: [PlatformSubtitleQualityGate.Reason]?,
        confidence: LocalASRConfidenceSummary?
    ) -> String? {
        let fallback = fallbackReasons.map { fallbackNote(for: $0) }
        let qualityCaveat: String?
        if confidence?.hasSevereQualityBlocker == true {
            // 重复循环 / 语言误判：识别可能彻底不可靠（不再硬失败，诚实告警 + 让用户决定）。
            qualityCaveat = CoreL10n.text(
                en: "Recognition on this Mac may have repeated itself or picked the wrong language, so these subtitles may be unreliable. Set the video language and try again, or use the video’s own subtitles.",
                zhHans: "本机识别可能卡在重复内容上或认错了语言，这份字幕不一定可靠。可以指定视频语言后重试，或改用视频自带的字幕。",
                zhHant: "本機辨識可能卡在重複內容上或認錯了語言，這份字幕不一定可靠。可以指定影片語言後重試，或改用影片自帶的字幕。")
        } else if confidence?.isLowQuality == true {
            qualityCaveat = CoreL10n.t(L.Queue.subtitleSourceLowConfidenceLocalASR)
        } else {
            qualityCaveat = nil
        }
        switch (fallback, qualityCaveat) {
        case let (reason?, caveat?): return "\(reason) · \(caveat)"
        case let (reason?, nil): return reason
        case let (nil, caveat?): return caveat
        case (nil, nil): return nil
        }
    }

    private func appendImportedSubtitleFileIfNeeded(
        files: [URL],
        request: DownloadRequest
    ) throws -> [URL] {
        guard let sourceURL = request.importedSubtitleFileURL else { return files }
        let ext = sourceURL.pathExtension.lowercased()
        guard ["srt", "vtt"].contains(ext) else { return files }
        if files.contains(where: { $0.path == sourceURL.path }) { return files }

        let language = SubtitleLanguageChoice
            .normalizedLanguageCode(request.effectivePreferredLanguageCode ?? "auto")
        let destination = try importedSubtitleDestination(
            in: request.destinationDirectory,
            languageCode: language.isEmpty ? "auto" : language,
            pathExtension: ext
        )
        if sourceURL.standardizedFileURL.path == destination.standardizedFileURL.path {
            var nextFiles = files
            nextFiles.append(sourceURL)
            return nextFiles
        }
        try FileManager.default.createDirectory(
            at: request.destinationDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: sourceURL, to: destination)
        var nextFiles = files
        nextFiles.append(destination)
        return nextFiles
    }

    private func importedSubtitleDestination(
        in directory: URL,
        languageCode: String,
        pathExtension ext: String
    ) throws -> URL {
        let safeLanguage = languageCode.map { character -> Character in
            character.isLetter || character.isNumber || character == "-" ? character : "-"
        }
        let stem = "imported-subtitle.\(String(safeLanguage))"
        return UniqueFilename.url(in: directory, stem: stem, ext: ext)
    }

    private func prepareLocalASRSourceSubtitleIfNeeded(
        files: [URL],
        request: DownloadRequest,
        id: UUID,
        generation: Int,
        control: TaskControlToken,
        asr: ASRRunResources
    ) async throws -> [URL] {
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        guard let languageCode = Self.localASRLanguageCode(in: request) else {
            return files
        }
        if let existing = Self.existingLocalASRSubtitle(in: files, languageCode: languageCode) {
            // A cue-planner fix reaches subtitles made before it: an unedited one is re-planned from
            // the transcript cache (no recognition). Not on a resumed run, which may reuse a
            // translation made from the subtitle as it is.
            if let localASRGenerator = asr.local, item(id)?.resumePlan == nil {
                _ = await Task.detached(priority: .utility) {
                    localASRGenerator.refreshStaleSourceSubtitle(existing)
                }.value
                guard isRunActive(id: id, generation: generation, control: control) else {
                    throw MoongateError.cancelled
                }
            }
            if Self.existingLocalASRSubtitleIsUsable(existing, languageCode: languageCode, request: request) {
                var nextFiles = files
                if !nextFiles.contains(existing) { nextFiles.append(existing) }
                return nextFiles
            }
        }
        guard let localASRGenerator = asr.local,
              let videoFile = files.first(where: { Self.videoExtensions.contains($0.pathExtension.lowercased()) }) else {
            return files
        }
        let promptMetadata = item(id).map { Self.localASRPromptMetadata(info: $0.info) }
            ?? ASRPromptMetadata(title: request.preferredTitle)
        update(id, generation: generation) {
            $0.stage = .downloading
            $0.clearProgress()
            $0.statusText = nil
            $0.isPostDownloadProcessing = true
            $0.postDownloadProcessingKind = .generic
            self.applyProgress(&$0, id: id, generation: generation, phase: .audioExtract, phaseProgress: nil)
        }
        let generated = try await localASRGenerator.generateSourceSubtitle(
            videoFile: videoFile,
            languageCode: languageCode,
            promptMetadata: promptMetadata,
            control: control
        ) { [weak self] progress in
            Task { @MainActor in
                guard let self, self.item(id)?.generation == generation else { return }
                self.applyASRProgress(id: id, generation: generation, progress)
            }
        }
        let sourceSRT = generated.url
        if generated.confidence?.qualityIssues.contains("nearEmptyTranscript") == true {
            throw MoongateError.downloadFailed(CoreL10n.text(
                en: "Recognition on this Mac found almost no words. Check the video language or recognition model, then try again, or use the video’s own subtitles or cloud recognition.",
                zhHans: "本机识别几乎没认出文字。请检查视频语言或识别模型后重试，也可以改用视频自带的字幕或云端识别。",
                zhHant: "本機辨識幾乎沒認出文字。請檢查影片語言或辨識模型後重試，也可以改用影片自帶的字幕或雲端辨識。"))
        }
        // 严重质量问题(重复循环/语言误判)**不再让整个任务失败**——whisper 是用户显式选择的源,没有更好的可换,
        // 硬失败只会让用户一无所得。与 autoBest 路径一致:照常产出字幕,由下方 localASRSourceNote 附诚实告警。
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        completeProgressPhase(id, generation: generation, phase: .audioExtract)
        completeProgressPhase(id, generation: generation, phase: .speechRecognition)
        completeProgressPhase(id, generation: generation, phase: .subtitleSegment)
        var nextFiles = files
        if !nextFiles.contains(sourceSRT) { nextFiles.append(sourceSRT) }
        let lowConfidenceNote = Self.localASRSourceNote(fallbackReasons: nil, confidence: generated.confidence)
        update(id, generation: generation) {
            $0.resultFiles = nextFiles
            $0.executedModels.transcription = asr.localModelLabel
            $0.clearProgress()
            $0.statusText = CoreL10n.t(L.Queue.localASRGeneratedSubtitleReady)
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
            if let lowConfidenceNote { $0.subtitleSourceNote = lowConfidenceNote }
        }
        return nextFiles
    }

    private func prepareCloudASRSourceSubtitleIfNeeded(
        files: [URL],
        request: DownloadRequest,
        id: UUID,
        generation: Int,
        control: TaskControlToken,
        asr: ASRRunResources
    ) async throws -> [URL] {
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        guard request.subtitleSourcePolicy == .cloudASR else { return files }
        guard let videoFile = files.first(where: { Self.videoExtensions.contains($0.pathExtension.lowercased()) }) else {
            return files
        }
        switch paidStageDecision(.cloudRecognition, id: id, generation: generation) {
        case .reuse(let recognized):
            var nextFiles = files
            if !nextFiles.contains(recognized) { nextFiles.append(recognized) }
            update(id, generation: generation) { $0.resultFiles = nextFiles }
            return nextFiles
        case .needsConfirmation:
            throw PaidStageConfirmationRequired(stage: .cloudRecognition)
        case .run:
            break
        }
        guard asr.cloud != nil else {
            throw MoongateError.downloadFailed(CoreL10n.t(L.Ready.cloudASRSetupRequired))
        }
        let languageCode = request.effectivePreferredLanguageCode
            ?? request.primarySubtitleTrack?.languageCode
            ?? "auto"
        update(id, generation: generation) {
            $0.stage = .downloading
            $0.clearProgress()
            $0.statusText = nil
            $0.isPostDownloadProcessing = true
            $0.postDownloadProcessingKind = .generic
            self.applyProgress(&$0, id: id, generation: generation, phase: .speechRecognition, phaseProgress: nil)
        }
        let promptMetadata = item(id).map { Self.localASRPromptMetadata(info: $0.info) }
            ?? ASRPromptMetadata(title: request.preferredTitle)
        await notePaidStageStarting(.cloudRecognition, id: id, generation: generation)
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        let generated = try await generateCloudASRSourceSubtitle(
            videoFile: videoFile,
            languageCode: languageCode,
            promptMetadata: promptMetadata,
            control: control,
            asr: asr
        )
        guard isRunActive(id: id, generation: generation, control: control) else {
            throw MoongateError.cancelled
        }
        completeProgressPhase(id, generation: generation, phase: .speechRecognition)
        completeProgressPhase(id, generation: generation, phase: .subtitleSegment)
        var nextFiles = files
        if !nextFiles.contains(generated.url) { nextFiles.append(generated.url) }
        update(id, generation: generation) {
            $0.resultFiles = nextFiles
            $0.cloudRecognitionSubtitle = generated.url
            $0.executedModels.transcription = asr.cloudModelLabel
            $0.clearProgress()
            $0.isPostDownloadProcessing = false
            $0.postDownloadProcessingKind = nil
        }
        return nextFiles
    }

    private func generateCloudASRSourceSubtitle(
        videoFile: URL,
        languageCode: String,
        promptMetadata: ASRPromptMetadata?,
        control: TaskControlToken,
        asr: ASRRunResources
    ) async throws -> GeneratedCloudASRSource {
        guard let cloudASRGenerator = asr.cloud else {
            throw MoongateError.downloadFailed(CoreL10n.t(L.Ready.cloudASRSetupRequired))
        }
        return try await cloudASRGenerator.generateSourceSubtitle(
            videoFile: videoFile,
            languageCode: languageCode,
            promptMetadata: promptMetadata,
            control: control
        )
    }

    private static func existingLocalASRSubtitleIsUsable(
        _ subtitle: URL,
        languageCode: String,
        request: DownloadRequest
    ) -> Bool {
        guard let raw = try? String(contentsOf: subtitle, encoding: .utf8) else { return false }
        let detectedLanguageCode = langCode(ofSubtitle: subtitle) ?? languageCode
        let languageHintCode = request.preferredTitle
            .flatMap { SubtitleLanguageRecommender.inferredLocalASRLanguageCode(title: $0) }
        let summary = LocalASRConfidence.assessSubtitle(
            raw: raw,
            fileName: subtitle.lastPathComponent,
            languageCode: detectedLanguageCode,
            requestedLanguageCode: languageCode,
            languageHintCode: languageHintCode
        )
        return !summary.hasSevereQualityBlocker
    }

    private func applyASRProgress(id: UUID, generation: Int, _ progress: ASRProgress) {
        update(id, generation: generation) {
            guard $0.stage == .downloading else { return }
            self.applyProgress(
                &$0,
                id: id,
                generation: generation,
                phase: Self.queuePhase(for: progress.phase),
                phaseProgress: progress.fraction
            )
        }
    }

    private static func queuePhase(for phase: ASRProgress.Phase) -> QueueProgressPhase {
        switch phase {
        case .modelDownload: return .modelDownload
        case .audioExtract: return .audioExtract
        case .speechRecognition: return .speechRecognition
        case .subtitleSegment: return .subtitleSegment
        }
    }

    private static func localASRLanguageCode(in request: DownloadRequest) -> String? {
        if let primarySubtitleTrack = request.primarySubtitleTrack {
            return primarySubtitleTrack.sourceKind == .localASR ? primarySubtitleTrack.languageCode : nil
        }
        guard shouldPrepareLocalASRSource(for: request) else { return nil }
        return request.requestedSubtitleTracks
            .first(where: { $0.sourceKind == .localASR })?
            .languageCode
    }

    /// A reused local-ASR subtitle is a valid source for a reprocess task and
    /// must not be blocked just because the local generator is no longer
    /// installed. Only require the generator when a fresh source is needed.
    private static func needsFreshLocalASRSource(
        for request: DownloadRequest,
        initialFiles: [URL]
    ) -> Bool {
        guard let languageCode = localASRLanguageCode(in: request) else { return false }
        guard let existing = existingLocalASRSubtitle(in: initialFiles, languageCode: languageCode) else {
            return true
        }
        return !existingLocalASRSubtitleIsUsable(
            existing,
            languageCode: languageCode,
            request: request
        )
    }

    private static func existingLocalASRSubtitle(in files: [URL], languageCode: String) -> URL? {
        let normalized = languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // auto / 空：whisper 产物名用的是“检测到的语言”（如 .local-asr.ja.srt），不会是 .local-asr.auto.srt。
        // 所以 auto/空 要通配命中任意已存在的 local-ASR 字幕，与 transcript cache 的 auto-wildcard 语义一致；
        // 否则完成项以 auto 重跑会因后缀不匹配而重复抽音频 / 重跑 whisper（BUG-C）。
        let wildcard = normalized.isEmpty || normalized == "auto"
        return files.first { file in
            guard isLocalASRSubtitle(file.lastPathComponent) else { return false }
            return wildcard || langCode(ofSubtitle: file) == normalized
        }
    }

    private static func shortReason(of error: Error) -> String {
        switch error.legacyMoongateError {
        case .translateFailed(let r)?, .burnFailed(let r)?, .downloadFailed(let r)?:
            return r
        default:
            return error.localizedDescription
        }
    }

    /// 从字幕文件名 "<名>.<lang>.srt/.vtt" 解析出 lang code（无法解析返回 nil）。
    nonisolated static func langCode(of file: URL) -> String? {
        let stem = file.deletingPathExtension().lastPathComponent
        guard let dotIndex = stem.lastIndex(of: ".") else { return nil }
        return String(stem[stem.index(after: dotIndex)...]).lowercased()
    }

    private static func langCode(ofSubtitle file: URL) -> String? {
        langCode(of: file)
    }

    /// 按主字幕来源挑翻译源字幕：大小写不敏感、允许前缀匹配。
    /// preferredTrack 命中时先按来源类型筛选，同语言 local ASR 和平台字幕不再互相抢源；
    /// 没有主来源时回退第一个非译文字幕，避免把上次译文当源二次翻译。
    /// 下载的文件名保留站点的原始语言码（`v.zh-TW.srt`），而 preferredLang 是归一后的
    /// （`zh-Hant`），所以先按主来源的原始语言码找。一并下载的平台目标语言字幕
    /// （`excludingTargetTrack`）是译文，任何一步（包括最后的回退）都不会被当成源。
    nonisolated static func pickSourceSubtitle(
        from files: [URL],
        preferredLang: String?,
        preferredTrack: SubtitleChoice? = nil,
        excludingTargetTrack targetTrack: SubtitleChoice? = nil
    ) -> URL? {
        let targetCode = targetTrack.map {
            $0.languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let subtitleFiles = files
            .filter { ["srt", "vtt"].contains($0.pathExtension.lowercased()) }
            .filter { file in
                guard let targetCode, !targetCode.isEmpty else { return true }
                let name = file.lastPathComponent
                let isPlatformFile = !TranslationLanguage.isTranslatedSubtitleFileName(name)
                    && !isLocalASRSubtitle(name) && !isCloudASRSubtitle(name) && !isImportedSubtitle(name)
                return !(isPlatformFile && langCode(of: file) == targetCode)
            }
            .sorted { subtitleSourceRank($0) < subtitleSourceRank($1) }
        if let preferredTrack, preferredTrack.sourceKind == .importedFile {
            if let importedPath = preferredTrack.metadata["path"],
               let exact = subtitleFiles.first(where: {
                   $0.path == importedPath
                       || $0.resolvingSymlinksInPath().path == URL(fileURLWithPath: importedPath).resolvingSymlinksInPath().path
                       || $0.lastPathComponent == URL(fileURLWithPath: importedPath).lastPathComponent
               }) {
                return exact
            }
            if let imported = subtitleFiles.first(where: { isImportedSubtitle($0.lastPathComponent) }) {
                return imported
            }
        }
        var languages: [String] = []
        if let raw = preferredTrack?.languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty {
            languages.append(raw)
        }
        if let lang = preferredLang?.lowercased(), !lang.isEmpty, !languages.contains(lang) {
            languages.append(lang)
        }
        for lang in languages {
            let matches = subtitleFiles.filter { file in
                guard let code = langCode(of: file) else { return false }
                return code == lang || code.hasPrefix(lang + "-") || lang.hasPrefix(code + "-")
            }
            if preferredTrack?.sourceKind == .localASR,
               let matched = matches.first(where: { isLocalASRSubtitle($0.lastPathComponent) }) {
                return matched
            }
            if let preferredTrack, preferredTrack.sourceKind != .localASR,
               let matched = matches.first(where: { !isLocalASRSubtitle($0.lastPathComponent) }) {
                return matched
            }
            if let matched = matches.first {
                return matched
            }
        }
        let nonTranslated = subtitleFiles.filter { file in
            !TranslationLanguage.isTranslatedSubtitleFileName(file.lastPathComponent)
        }
        return nonTranslated.first ?? subtitleFiles.first
    }

    private nonisolated static func subtitleSourceRank(_ file: URL) -> Int {
        if isCloudASRSubtitle(file.lastPathComponent) { return -3 }
        if isImportedSubtitle(file.lastPathComponent) { return -2 }
        if isLocalASRSubtitle(file.lastPathComponent) { return -1 }
        switch file.pathExtension.lowercased() {
        case "vtt": return 0
        case "srt": return 1
        default: return 2
        }
    }

    private nonisolated static func nonEmptyModel(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func isLocalASRSubtitle(_ fileName: String) -> Bool {
        fileName.lowercased().contains(".local-asr.")
    }

    private nonisolated static func isCloudASRSubtitle(_ fileName: String) -> Bool {
        fileName.lowercased().contains(".cloud-asr.")
    }

    private nonisolated static func isImportedSubtitle(_ fileName: String) -> Bool {
        fileName.lowercased().hasPrefix("imported-subtitle.")
    }

    private static func ensureSRTSubtitle(_ file: URL) throws -> URL {
        if file.pathExtension.lowercased() == "srt" { return file }
        return try cleanSRTFile(at: file).output
    }
}

/// One task of the pipeline (the app calls it `QueueManager.QueueItem`).
public typealias PipelineItem = PipelineRunner.PipelineItem

/// How a task resumed after a force quit treats what it may already have done.
public struct PipelineResumePlan: Equatable, Sendable {
    /// The person said Continue: paid stages may run again.
    public var paidStagesConfirmed: Bool
    /// A writer an earlier app process left behind; the run stops it before it starts its own.
    public var orphanedWriter: ProcessIdentity?
    /// Paid stages the task had started before the force quit. Only these ask first.
    public var paidStagesStartedBefore: Set<JobRecord.PaidStage>
    /// More writers left behind beside `orphanedWriter` (a playback conversion ran beside
    /// recognition). The run stops them all.
    public var otherOrphanedWriters: [ProcessIdentity]

    public init(
        paidStagesConfirmed: Bool,
        orphanedWriter: ProcessIdentity?,
        paidStagesStartedBefore: Set<JobRecord.PaidStage> = [],
        otherOrphanedWriters: [ProcessIdentity] = []
    ) {
        self.paidStagesConfirmed = paidStagesConfirmed
        self.orphanedWriter = orphanedWriter
        self.paidStagesStartedBefore = paidStagesStartedBefore
        self.otherOrphanedWriters = otherOrphanedWriters
    }
}

/// Thrown inside a resumed, unconfirmed run right before a paid stage.
struct PaidStageConfirmationRequired: Error {
    let stage: JobRecord.PaidStage
}
