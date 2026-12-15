import Foundation
import MoongateCore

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

    /// The queue's tasks, as facts the task mapper reads.
    func taskFacts() -> [TaskFacts]

    /// Links the add queue is waiting to read, reading, or could not read.
    func pendingAdds() -> [HostPendingAdd]

    /// The add choices to offer and the Mac's remembered ones.
    func addDefaults() -> HostAddDefaults

    /// What adding links with this choice would run, from the Mac's settings
    /// now. nil: the Mac cannot run this combination.
    func addPlan(for choice: HostAddChoice) -> HostAddPlan?

    /// The cover the app already has on disk (at most 640 px wide), if any.
    /// Never fetches anything.
    func cachedCover(itemID: UUID) async -> Data?

    /// Hands links to the app's own add queue (parsing, de-duplication and
    /// the format choice stay the app's). False when the queue is not ready.
    @discardableResult
    func submitAdd(links: [String], choice: HostAddChoice) -> Bool

    /// Runs one task control. The host has checked the paid and attention
    /// rules in the same main-actor turn; the app checks them again: resume
    /// and every retry are refused while the task waits for a paid yes, and
    /// only `confirmPaid` continues it.
    @discardableResult
    func perform(_ action: HostQueueAction, on task: HostTaskRef) -> Bool
}

public enum HostChange: Sendable, Equatable {
    case library
    case tasks
}

/// One library item with its latest version's files resolved.
public struct HostLibraryRecord: Sendable, Equatable {
    public var item: LibraryItem
    /// The queue's live state while the item is being processed.
    public var live: ProcessingSummary?
    /// The latest version's files, where the library knows them.
    public var files: [HostArtifactFile]

    public init(item: LibraryItem, live: ProcessingSummary? = nil, files: [HostArtifactFile] = []) {
        self.item = item
        self.live = live
        self.files = files
    }

    public var processing: ProcessingSummary? { live ?? item.latestVersion?.processing }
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
