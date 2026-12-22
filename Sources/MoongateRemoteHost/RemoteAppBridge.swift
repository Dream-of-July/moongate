import Foundation
import MoongateCore
import MoongateRemoteCore

public typealias HostAddAdmission = AddReply.Admission
public typealias HostRemoval = RemoveItemReply
public typealias HostVideoUpload = VideoUpload
public typealias HostUploadReply = UploadReply
public typealias HostTransferFailure = RemoteFailure
public typealias HostPairingCheck = PairingCheck

/// What the phone host needs from the Moongate app, and nothing more. The app's
/// models (queue, library workspace, add queue) are internal to the app target,
/// so the app implements this in one adapter file (`AppRemoteBridge`); that file
/// is the only place that adds links, controls tasks or confirms payment.
///
/// Everything here runs on the main actor, like the app's models. Values that
/// leave it are Sendable copies; the host does its file work off the main actor.
@MainActor
public protocol RemoteAppBridge: AnyObject {
    /// The app's version, shown on the phone's Mac page.
    var hostVersion: String { get }

    /// The same for every bridge over the same app models: attaching a new
    /// bridge over the same models again changes nothing.
    var attachmentID: ObjectIdentifier { get }

    /// Waits until the library is loaded and the add queue has restored its
    /// links, then says whether this copy of the app owns the job file. A
    /// second running copy must never serve phones (two hosts, one library).
    func waitUntilReady() async -> Bool

    /// Calls `handler` after the library or the task list changed. A new
    /// call replaces the earlier handler (each start of the service makes a
    /// new source); the handler may be called often (progress).
    func observeChanges(_ handler: @escaping @MainActor (HostChange) -> Void)

    /// The library as the main window shows it. With `resolvingFiles`, every
    /// file of each item's latest version is resolved; without, `files` is
    /// empty, which is all the revision needs.
    func libraryRecords(resolvingFiles: Bool) -> [HostLibraryRecord]

    /// One item of `libraryRecords()`, without building the rest.
    func libraryRecord(id: UUID) -> HostLibraryRecord?

    func removeVideo(id: UUID, check: @escaping HostPairingCheck) async throws -> HostRemoval
    func prepareUpload(_ upload: HostVideoUpload) throws -> URL
    func importUpload(_ upload: HostVideoUpload, file: URL, root: URL) async throws -> HostUploadReply

    /// The queue's tasks, as facts the task mapper reads.
    func taskFacts() -> [TaskFacts]

    /// Links the add queue is waiting to read, reading, or could not read.
    func pendingAdds() -> [HostPendingAdd]

    /// The add choices to offer and the Mac's remembered ones.
    func addDefaults() -> HostAddDefaults

    /// Credentials are hydrated only after the user accepts the Mac offer.
    func summarySettings(confirmed: Bool) -> AppSettings
    func resolveSummaryService(_ offer: VideoSummaryOffer) async throws -> AppSettings

    /// What adding links with this choice would run, from the Mac's settings
    /// now. nil: the Mac cannot run this combination.
    func addPlan(for choice: HostAddChoice) -> HostAddPlan?

    /// The cover the app already has on disk (at most 640 px wide), if any.
    /// Never fetches anything.
    func cachedCover(itemID: UUID) async -> Data?

    /// Puts the item's subtitle times back on the video's clock when old
    /// local recognition left them running ahead, as opening the player on
    /// the Mac does, and returns once that is done or nothing needed doing.
    /// Only speech detection runs, once per subtitle file; the host bounds
    /// how long a phone waits for it.
    func prepareSubtitlesForPhone(itemID: UUID) async

    /// Read-only exact links from this input already active in this Mac.
    func queuedAddLinks(in links: [String]) -> Set<String>

    /// Hands links to the app's own add queue and returns its synchronous
    /// admission decisions. Nil when the queue is not ready.
    func submitAdd(links: [String], choice: HostAddChoice) -> [HostAddAdmission]?

    /// Runs one task control. The host has checked the paid and attention
    /// rules in the same main-actor turn; the app checks them again: resume
    /// and every retry are refused while the task waits for a paid yes, and
    /// only `confirmPaid` continues it.
    @discardableResult
    func perform(_ action: HostQueueAction, on task: HostTaskRef) -> Bool

    /// What the Mac's 重新处理 sheet would open with for this item; nil when
    /// the library has no such item.
    func reprocessDefaults(itemID: UUID) -> HostReprocessDefaults?

    /// Starts a new pass over a finished item, as the 重新处理 sheet does,
    /// without opening anything on the Mac's screen. `approve` is called with
    /// what the pass would pay for, worked out with the settings it runs with,
    /// in the same main-actor turn that starts it; when it throws, nothing is
    /// started and the error comes out of this call.
    func submitReprocess(
        itemID: UUID, choice: HostReprocessChoice, approve: @Sendable (PaidStepPlanner.Plan) throws -> Void
    ) async throws -> HostReprocessOutcome
}

public enum HostChange: Sendable, Equatable {
    case library
    case tasks
}

/// One library item with its watched version's files resolved
/// (`LibraryItem.phoneVersion`).
public struct HostLibraryRecord: Sendable, Equatable {
    public var item: LibraryItem
    /// The queue's live state while the item is being processed.
    public var live: ProcessingSummary?
    /// The files of `item.phoneVersion`, where the library knows them.
    public var files: [HostArtifactFile]

    public init(item: LibraryItem, live: ProcessingSummary? = nil, files: [HostArtifactFile] = []) {
        self.item = item
        self.live = live
        self.files = files
    }

    public var processing: ProcessingSummary? { live ?? item.latestVersion?.processing }
}

extension LibraryItem {
    /// The version the phone plays and reads subtitles from: the newest one,
    /// unless it is still being made. Processing again adds its version at
    /// once and fills it as it goes (the video is copied in, the subtitles
    /// come later), so until it is done the newest finished version that has
    /// a video stands in. With none, as on a first download, the newest.
    /// The progress the phone shows still comes from the newest
    /// (`HostLibraryRecord.processing`).
    public var phoneVersion: LibraryVersion? {
        guard let latest = latestVersion else { return nil }
        guard latest.processing.state.isActive else { return latest }
        return versions
            .filter { version in
                version.id != latest.id && !version.processing.state.isActive
                    && version.artifacts.contains { $0.role == .video || $0.role == .renderedVideo }
            }
            .max { lhs, rhs in
                lhs.number == rhs.number ? lhs.createdAt < rhs.createdAt : lhs.number < rhs.number
            } ?? latest
    }
}

public struct HostArtifactFile: Sendable, Equatable {
    public var artifact: LibraryArtifact
    /// The file, inside `root` (the app checks the relative path).
    public var url: URL
    /// The library folder the artifact's path is relative to. A served file
    /// must still be inside it once symlinks are resolved.
    public var root: URL

    public init(artifact: LibraryArtifact, url: URL, root: URL) {
        self.artifact = artifact
        self.url = url
        self.root = root
    }
}

/// A link in the app's add queue.
public struct HostPendingAdd: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case waiting
        case preparing
        case reading
        case updatingComponents
        /// One sentence from the app, already in the Mac's language.
        case failed(String)
    }

    public var id: UUID
    public var link: String
    /// Known once a failed read found it.
    public var title: String?
    public var state: State
    public var addedAt: Date
    /// The run the link was added with, as it would start now. A retry reads
    /// the link again and starts this run.
    public var plan: HostAddPlan?

    public init(id: UUID, link: String, title: String? = nil, state: State, addedAt: Date, plan: HostAddPlan? = nil) {
        self.id = id
        self.link = link
        self.title = title
        self.state = state
        self.addedAt = addedAt
        self.plan = plan
    }
}

/// The phone's add choice in the app's terms.
public struct HostAddChoice: Sendable, Equatable {
    public enum Output: String, Sendable, Equatable, CaseIterable {
        case videoOnly, subtitleFile, burnIn
    }

    public var output: Output
    /// nil: no translation.
    public var targetLanguage: String?
    /// nil: the Mac's default.
    public var resolution: DownloadResolution?
    public var screenText: Bool
    public var glosses: Bool

    public init(output: Output, targetLanguage: String?, resolution: DownloadResolution? = nil, screenText: Bool = false, glosses: Bool = false) {
        self.output = output
        self.targetLanguage = targetLanguage
        self.resolution = resolution
        self.screenText = screenText
        self.glosses = glosses
    }
}

/// The choices of the Mac's 重新处理 sheet. nil keeps what the item has.
public struct HostReprocessChoice: Sendable, Equatable {
    /// The sheet's 输出格式 (`DownloadFormatChoice`).
    public enum Format: String, Sendable, Equatable, CaseIterable {
        case automatic, original, mp4H264, mp4H265, mkv
    }

    /// The sheet's 字幕识别 (`DownloadRecognitionChoice`).
    public enum Recognition: String, Sendable, Equatable, CaseIterable {
        case automatic, local, cloud
    }

    public var output: HostAddChoice.Output
    /// nil: no translation.
    public var targetLanguage: String?
    /// nil: 保持当前画质.
    public var resolution: DownloadResolution?
    public var format: Format?
    public var subtitleStyle: SubtitleStyle?
    public var recognition: Recognition?

    public init(
        output: HostAddChoice.Output, targetLanguage: String?, resolution: DownloadResolution? = nil,
        format: Format? = nil, subtitleStyle: SubtitleStyle? = nil, recognition: Recognition? = nil
    ) {
        self.output = output
        self.targetLanguage = targetLanguage
        self.resolution = resolution
        self.format = format
        self.subtitleStyle = subtitleStyle
        self.recognition = recognition
    }
}

/// What the 重新处理 sheet opens with for one item.
public struct HostReprocessDefaults: Sendable, Equatable {
    /// The item's own choices, every one filled in.
    public var choice: HostReprocessChoice
    public var languages: [HostAddDefaults.Language]
    /// The item has one exact format, so 画质 also offers 保持当前画质.
    public var keepsCurrentQuality: Bool
    public var offersUntranslatedFile: Bool
    /// Why the Mac would not offer 重新处理 for it now; nil when it would.
    public var unavailable: HostReprocessRefusal?

    public init(
        choice: HostReprocessChoice, languages: [HostAddDefaults.Language], keepsCurrentQuality: Bool,
        offersUntranslatedFile: Bool, unavailable: HostReprocessRefusal? = nil
    ) {
        self.choice = choice
        self.languages = languages
        self.keepsCurrentQuality = keepsCurrentQuality
        self.offersUntranslatedFile = offersUntranslatedFile
        self.unavailable = unavailable
    }
}

public enum HostReprocessOutcome: Sendable, Equatable {
    /// With what it pays for, as `approve` saw it.
    case started(PaidStepPlanner.Plan)
    case refused(HostReprocessRefusal)
}

/// Why the Mac did not remove or take a video, said to the phone in its
/// language (Chinese), with what to do about it.
extension RemoteFailure {
    public static let unclearOwnership = Self(.refused, "无法确认文件归属，请在 Mac 上检查资料库")
    public static let partlyRemoved = Self(.hostError, "部分文件或记录未能移除，请在 Mac 上检查")
    public static let recognitionNotSetUp = Self(.refused, "请先在 Mac 上设置字幕识别")
    public static let cannotProcess = Self(.refused, "Mac 现在无法处理这个视频")
    public static let folderChanged = Self(.refused, "Mac 上的导入目录已更改，请重新上传")
    public static let cannotCreateFolder = Self(.hostError, "Mac 无法创建视频目录")
    public static let cannotSave = Self(.hostError, "Mac 无法保存视频")
}

/// Why the Mac does not start a new pass the phone asked for. Each is said
/// to the phone in its language (Chinese), with what to do about it.
public enum HostReprocessRefusal: Sendable, Equatable {
    /// The library has no such item now.
    case gone
    /// A task works on the item.
    case busy
    /// The latest version has no video to work from.
    case noVideo
    /// The library cannot be written to now.
    case libraryUnavailable
    case retiming
    /// These choices change nothing the pass would make.
    case noChange
    /// The pass downloads again, and the saved link cannot.
    case needsOriginalLink
    case needsBurner
    case cloudRecognitionNotSetUp
    case translationNotSetUp
    case screenshotConsentNeeded
    /// A choice the sheet does not offer for this item.
    case unsupportedChoice
    /// The app could not start it; its reason when the Mac shows Chinese,
    /// so the phone never mixes in another language.
    case failed(String?)

    public var message: String {
        switch self {
        case .gone: return "找不到这个视频，它可能已从 Mac 上移除"
        case .busy: return "这个视频正在处理，处理完再试"
        case .noVideo: return "这个视频没有可用的视频文件，不能重新处理"
        case .libraryUnavailable: return "Mac 上的资料库现在打不开，请先在 Mac 上处理"
        case .retiming: return "Mac 正在对齐字幕时间，完成后再试"
        case .noChange: return "这样改不会让结果有变化"
        case .needsOriginalLink: return "这样改要重新下载视频，但保存的链接不完整，请在 Mac 上用原链接重新添加"
        case .needsBurner: return "Mac 上还缺把字幕压进画面的组件，请先在 Mac 上安装"
        case .cloudRecognitionNotSetUp: return "Mac 上的云端识别还没设置好，请先在 Mac 上设置"
        case .translationNotSetUp: return PaidStepPlanner.translationNotSetUp
        case .screenshotConsentNeeded: return PaidStepPlanner.screenshotConsentNeeded
        case .unsupportedChoice: return "Mac 上的月之门现在不能这样重新处理"
        case .failed(let reason):
            guard let reason, !reason.isEmpty else { return "Mac 没能开始重新处理，请在 Mac 上再试一次" }
            return reason.hasSuffix("。") ? String(reason.dropLast()) : reason
        }
    }
}

/// What a run with one add choice would do, from the Mac's settings now.
public struct HostAddPlan: Sendable, Equatable {
    /// The settings the task would freeze (the configuration applied to the
    /// Mac's settings).
    public var settings: AppSettings
    /// The task translates its subtitles with a translation service.
    public var translates: Bool
    /// The task picks a subtitle source, so recognition may run.
    public var picksSubtitleSource: Bool
    public var policy: SubtitleSourcePolicy
    /// Cloud recognition is set up and agreed to, so it may step in.
    public var cloudRecognitionAvailable: Bool
    /// Why translation cannot run at all (a service that is not filled in).
    public var setupProblem: String?

    public init(
        settings: AppSettings, translates: Bool, picksSubtitleSource: Bool, policy: SubtitleSourcePolicy,
        cloudRecognitionAvailable: Bool = false, setupProblem: String? = nil
    ) {
        self.settings = settings
        self.translates = translates
        self.picksSubtitleSource = picksSubtitleSource
        self.policy = policy
        self.cloudRecognitionAvailable = cloudRecognitionAvailable
        self.setupProblem = setupProblem
    }

    /// The paid steps of this run.
    public var paidPlan: PaidStepPlanner.Plan {
        PaidStepPlanner.plan(PaidStepPlanner.Input(
            settings: settings, translates: translates, picksSubtitleSource: picksSubtitleSource,
            policy: policy, cloudRecognitionAvailable: cloudRecognitionAvailable
        ))
    }
}

/// The add sheet's starting point.
public struct HostAddDefaults: Sendable, Equatable {
    public struct Language: Sendable, Equatable {
        public var code: String
        public var name: String
        public init(code: String, name: String) {
            self.code = code
            self.name = name
        }
    }

    public var choice: HostAddChoice
    public var languages: [Language]
    /// Translation is set up; without it the phone offers only the video.
    public var canTranslate: Bool
    /// The settings translation would use now, to name a paid service.
    public var settings: AppSettings

    public init(choice: HostAddChoice, languages: [Language], canTranslate: Bool, settings: AppSettings) {
        self.choice = choice
        self.languages = languages
        self.canTranslate = canTranslate
        self.settings = settings
    }
}

/// Which list a task id points into.
public enum HostTaskRef: Sendable, Equatable, Hashable {
    case queue(UUID)
    case pendingAdd(UUID)

    /// The phone's opaque id.
    public var id: String {
        switch self {
        case .queue(let id): return "q-" + id.uuidString
        case .pendingAdd(let id): return "a-" + id.uuidString
        }
    }

    public init?(id: String) {
        guard id.count > 2, let uuid = UUID(uuidString: String(id.dropFirst(2))) else { return nil }
        switch id.prefix(2) {
        case "q-": self = .queue(uuid)
        case "a-": self = .pendingAdd(uuid)
        default: return nil
        }
    }
}

/// The app's controls, one to one.
public enum HostQueueAction: String, Sendable, Equatable, CaseIterable {
    case pause, resume, cancel, remove, retry
    /// Retry after repairing the download components.
    case retryRepairingComponents
    case usePlatformSubtitles, useGeneratedSubtitles
    /// The person approved the paid step a resumed task waits for.
    case confirmPaid
}

extension RemoteAppBridge {
    public func removeVideo(id: UUID, check: @escaping HostPairingCheck) async throws -> HostRemoval {
        throw RemoteFailure(.unsupported, "这台 Mac 还不支持移除视频")
    }

    public func prepareUpload(_ upload: HostVideoUpload) throws -> URL {
        throw RemoteFailure(.unsupported, "这台 Mac 还不支持接收视频")
    }

    public func importUpload(_ upload: HostVideoUpload, file: URL, root: URL) async throws -> HostUploadReply {
        throw RemoteFailure(.unsupported, "这台 Mac 还不支持接收视频")
    }

    public func queuedAddLinks(in links: [String]) -> Set<String> { [] }

    public func summarySettings(confirmed: Bool) -> AppSettings { addDefaults().settings }

    public func resolveSummaryService(_ offer: VideoSummaryOffer) async throws -> AppSettings {
        let approved = summarySettings(confirmed: true)
        guard approved.videoSummaryOffer == offer else { throw VideoSummary.Failure.confirmationRequired }
        return approved
    }
}
