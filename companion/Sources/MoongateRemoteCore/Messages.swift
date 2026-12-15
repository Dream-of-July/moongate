import Foundation

/// Constants both ends agree on. Bump `version` only for a change an older
/// peer cannot ignore; new optional fields do not need it.
public enum RemoteProtocol {
    public static let version = 1
    public static let alpn = Data("moongate-remote/1".utf8)
    /// Size of one read from a file and of one write to a stream.
    public static let chunkSize = 256 * 1024
    /// A request is small JSON; an add request with a pasted list of links is
    /// the largest.
    public static let maxRequestBytes = 256 * 1024
    /// One JSON frame: a library snapshot of a few thousand items fits.
    public static let maxFrameBytes = 16 * 1024 * 1024
}

// MARK: - Requests

/// One request per bidirectional stream. The phone writes it and finishes its
/// side; the host answers with a `ReplyHeader` frame and, depending on the
/// request, one JSON frame, raw bytes, or a sequence of event frames.
public enum RemoteRequest: Codable, Equatable, Sendable {
    /// Allowed before pairing: says who the phone is and what it can decode.
    case hello(Hello)
    /// Allowed before pairing: trades the one-time code from the QR for a
    /// place in the host's device list.
    case pair(PairRequest)
    case library
    case subtitles(itemID: String)
    /// JPEG bytes, at most `maxPixelWidth` wide.
    case cover(itemID: String, maxPixelWidth: Int)
    /// Raw bytes of a byte range of one file.
    case read(fileID: String, offset: Int64, length: Int64)
    /// A long-lived stream of `RemoteEvent` frames.
    case subscribe
    /// The Mac's remembered add choices and what it can do, to fill the
    /// phone's add sheet.
    case addOptions
    /// What adding these links would do, including any paid step, without
    /// starting anything.
    case previewAdd(AddRequest)
    case add(AddRequest)
    case control(ControlRequest)
    /// The phone forgets this Mac; the host drops the device too.
    case unpair
}

public struct Hello: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var appVersion: String
    public var deviceName: String
    public var deviceModel: String
    /// Codecs this device decodes, so the host can tell which files need a
    /// playback copy for it.
    public var decoders: Set<VideoCodec>

    public init(protocolVersion: Int = RemoteProtocol.version, appVersion: String, deviceName: String, deviceModel: String, decoders: Set<VideoCodec>) {
        self.protocolVersion = protocolVersion
        self.appVersion = appVersion
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.decoders = decoders
    }
}

public struct HelloReply: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var hostName: String
    public var hostVersion: String
    public var capabilities: Set<HostCapability>
    /// False until this device has paired: the phone then shows pairing.
    public var paired: Bool

    public init(protocolVersion: Int = RemoteProtocol.version, hostName: String, hostVersion: String, capabilities: Set<HostCapability>, paired: Bool) {
        self.protocolVersion = protocolVersion
        self.hostName = hostName
        self.hostVersion = hostVersion
        self.capabilities = capabilities
        self.paired = paired
    }
}

/// What a host offers. The phone hides what is missing instead of showing
/// controls that would fail.
public enum HostCapability: String, Codable, Sendable, CaseIterable {
    case library, subtitles, covers, events, add, control
}

public struct PairRequest: Codable, Equatable, Sendable {
    public var code: String
    public var deviceName: String
    public var deviceModel: String

    public init(code: String, deviceName: String, deviceModel: String) {
        self.code = code
        self.deviceName = deviceName
        self.deviceModel = deviceModel
    }
}

public struct PairReply: Codable, Equatable, Sendable {
    public var hostName: String
    public init(hostName: String) { self.hostName = hostName }
}

// MARK: - Replies

/// First frame of every reply.
public struct ReplyHeader: Codable, Equatable, Sendable {
    public var ok: Bool
    public var failure: RemoteFailure?
    /// For raw replies (`read`, `cover`): how many bytes follow.
    public var byteCount: Int64?
    /// For `read`: the whole file's size.
    public var totalSize: Int64?
    public var contentType: String?

    public init(ok: Bool, failure: RemoteFailure? = nil, byteCount: Int64? = nil, totalSize: Int64? = nil, contentType: String? = nil) {
        self.ok = ok
        self.failure = failure
        self.byteCount = byteCount
        self.totalSize = totalSize
        self.contentType = contentType
    }

    public static let success = ReplyHeader(ok: true)
    public static func failed(_ failure: RemoteFailure) -> ReplyHeader { ReplyHeader(ok: false, failure: failure) }
}

/// Why a request failed. `message` is one sentence in the host's language,
/// fit to show as is.
public struct RemoteFailure: Codable, Equatable, Sendable, Error, CustomStringConvertible {
    public enum Code: String, Codable, Sendable {
        case notPaired, pairingClosed, pairingCodeWrong, notFound, outOfRange
        case unsupported, badRequest, versionTooNew, needsPaidConfirmation, refused, hostError
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { message }
}

// MARK: - Library

public struct LibrarySnapshot: Codable, Equatable, Sendable {
    /// Changes whenever anything in `items` changes; events carry it so the
    /// phone refetches only when needed.
    public var revision: String
    public var items: [RemoteItem]

    public init(revision: String, items: [RemoteItem]) {
        self.revision = revision
        self.items = items
    }
}

public struct RemoteItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable {
        case ready, processing, needsAttention, failed
    }

    public var id: String
    public var title: String
    /// "YouTube", "Bilibili" … when known.
    public var site: String?
    public var addedAt: Date
    public var updatedAt: Date
    public var isPinned: Bool
    public var tags: [String]
    public var duration: Double?
    public var state: State
    /// What the Mac is doing with it; nil when ready. Each side words it
    /// with `RemoteWording`.
    public var stage: RemoteStage?
    public var progress: Double?
    public var files: [RemoteFile]
    public var subtitleTracks: [RemoteSubtitleTrack]
    public var hasScreenText: Bool
    /// Changes when the cover changes; nil when there is none.
    public var coverRevision: String?

    public init(
        id: String, title: String, site: String? = nil, addedAt: Date, updatedAt: Date,
        isPinned: Bool = false, tags: [String] = [], duration: Double? = nil, state: State = .ready,
        stage: RemoteStage? = nil, progress: Double? = nil, files: [RemoteFile] = [],
        subtitleTracks: [RemoteSubtitleTrack] = [], hasScreenText: Bool = false, coverRevision: String? = nil
    ) {
        self.id = id
        self.title = title
        self.site = site
        self.addedAt = addedAt
        self.updatedAt = updatedAt
        self.isPinned = isPinned
        self.tags = tags
        self.duration = duration
        self.state = state
        self.stage = stage
        self.progress = progress
        self.files = files
        self.subtitleTracks = subtitleTracks
        self.hasScreenText = hasScreenText
        self.coverRevision = coverRevision
    }
}

public struct RemoteFile: Codable, Equatable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable {
        /// The download as it came, without burned subtitles.
        case original
        /// The Mac's H.265 copy made for playback.
        case playbackCopy
        /// Subtitles burned into the picture.
        case burned
    }

    /// Opaque: never a path. The host maps it back to a file it serves.
    public var id: String
    public var name: String
    public var role: Role
    public var size: Int64
    /// Lowercased extension: "mp4", "mov", "mkv" …
    public var container: String
    public var video: VideoTrackInfo?

    public init(id: String, name: String, role: Role, size: Int64, container: String, video: VideoTrackInfo? = nil) {
        self.id = id
        self.name = name
        self.role = role
        self.size = size
        self.container = container
        self.video = video
    }
}

public struct VideoTrackInfo: Codable, Equatable, Hashable, Sendable {
    public var codec: VideoCodec
    public var width: Int
    public var height: Int

    public init(codec: VideoCodec, width: Int, height: Int) {
        self.codec = codec
        self.width = width
        self.height = height
    }
}

public enum VideoCodec: String, Codable, Sendable, CaseIterable {
    case h264, hevc, av1, vp9, prores, other

    /// From a format description's media subtype, e.g. "hvc1".
    public init(fourCC: String) {
        switch fourCC.lowercased() {
        case "avc1", "avc3": self = .h264
        case "hvc1", "hev1", "dvh1", "dvhe": self = .hevc
        case "av01": self = .av1
        case "vp09": self = .vp9
        case let s where s.hasPrefix("ap") && s.count == 4: self = .prores
        default: self = .other
        }
    }

    public var displayName: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "H.265"
        case .av1: return "AV1"
        case .vp9: return "VP9"
        case .prores: return "ProRes"
        case .other: return "其他编码"
        }
    }
}

public struct RemoteSubtitleTrack: Codable, Equatable, Hashable, Sendable {
    /// Language of the speech, e.g. "ja".
    public var originalLanguage: String?
    /// Language of the translation, e.g. "zh-Hans"; nil when not translated.
    public var targetLanguage: String?

    public init(originalLanguage: String?, targetLanguage: String?) {
        self.originalLanguage = originalLanguage
        self.targetLanguage = targetLanguage
    }
}

public struct RemoteSubtitles: Codable, Equatable, Sendable {
    public var originalLanguage: String?
    public var targetLanguage: String?
    /// Sorted by start.
    public var cues: [RemoteCue]

    public init(originalLanguage: String?, targetLanguage: String?, cues: [RemoteCue]) {
        self.originalLanguage = originalLanguage
        self.targetLanguage = targetLanguage
        self.cues = cues.sorted { $0.start < $1.start }
    }
}

public struct RemoteCue: Codable, Equatable, Hashable, Sendable {
    public var start: Double
    public var end: Double
    public var original: String
    /// nil when this cue was not translated.
    public var translation: String?

    public init(start: Double, end: Double, original: String, translation: String? = nil) {
        self.start = start
        self.end = end
        self.original = original
        self.translation = translation
    }
}

// MARK: - Live state

/// Where a video is in the Mac's work, structured so the Mac app and the
/// phone word it the same way (`RemoteWording`).
public enum RemoteStage: String, Codable, Sendable, CaseIterable {
    /// Waiting for a free slot.
    case queued
    /// Reading the link: title, formats.
    case preparing
    case downloading
    /// Speech recognition.
    case recognizing
    case translating
    /// Reading text in the picture.
    case screenText
    /// Burning subtitles into the picture.
    case burning
    /// Making a copy that plays everywhere.
    case converting
    case paused
    /// Stopped until the person decides something.
    case needsAttention
    case failed
    case done
    case cancelled
}

public enum RemoteEvent: Codable, Equatable, Sendable {
    /// The library changed; refetch when `revision` differs.
    case library(revision: String)
    /// The whole list of open tasks, at most twice a second.
    case tasks([RemoteTask])
    /// The host is shutting down or turned phone access off.
    case closing(reason: String)
}

public struct RemoteTask: Codable, Equatable, Hashable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable {
        case queued, running, paused, waiting, failed, done, cancelled
    }

    public enum Attention: String, Codable, Sendable {
        /// A paid step needs an explicit yes. Resume does not give it.
        case paidConfirmation
        /// Choose between the platform's subtitles and generated ones.
        case subtitleSource
        /// Sign in on the Mac. The phone cannot do it; it can only cancel.
        case login
        /// A component on the Mac needs repair; `retry` repairs and retries.
        case components
    }

    public enum Action: String, Codable, Sendable, CaseIterable {
        case pause, resume, cancel, retry, confirmPaid, usePlatformSubtitles, useGeneratedSubtitles, remove
    }

    public var id: String
    public var itemID: String?
    public var title: String
    /// "YouTube", "Bilibili" … when known.
    public var site: String?
    public var state: State
    /// What it is doing now; words come from `RemoteWording`.
    public var stage: RemoteStage
    /// 0…1 over the whole task, when known.
    public var progress: Double?
    public var remainingSeconds: Double?
    public var attention: Attention?
    /// One sentence for a failure or a wait.
    public var message: String?
    public var actions: Set<Action>
    /// Actions in `actions` that would start paid work with the Mac's
    /// settings now (a retry that translates again, say). The phone must
    /// send them with `paidStepsConfirmed` after an explicit yes.
    public var paidActions: Set<Action>
    /// What each paid action would pay for and who is paid, so the phone can
    /// say it before asking; `confirmPaid` has one too while the task waits
    /// for payment. The phone sends back what it showed.
    public var paidPlans: [PaidPlan]

    public struct PaidPlan: Codable, Hashable, Sendable {
        public var action: Action
        public var steps: [AddPreview.PaidStep]
        /// e.g. "DeepSeek"; nil when the Mac cannot name it.
        public var service: String?

        public init(action: Action, steps: [AddPreview.PaidStep], service: String?) {
            self.action = action
            self.steps = steps
            self.service = service
        }
    }

    public func paidPlan(for action: Action) -> PaidPlan? {
        paidPlans.first { $0.action == action }
    }

    public init(
        id: String, itemID: String? = nil, title: String, site: String? = nil, state: State, stage: RemoteStage,
        progress: Double? = nil, remainingSeconds: Double? = nil, attention: Attention? = nil,
        message: String? = nil, actions: Set<Action> = [], paidActions: Set<Action> = [], paidPlans: [PaidPlan] = []
    ) {
        self.id = id
        self.itemID = itemID
        self.title = title
        self.site = site
        self.state = state
        self.stage = stage
        self.progress = progress
        self.remainingSeconds = remainingSeconds
        self.attention = attention
        self.message = message
        self.actions = actions
        self.paidActions = paidActions
        self.paidPlans = paidPlans
    }

    private enum CodingKeys: String, CodingKey {
        case id, itemID, title, site, state, stage, progress, remainingSeconds, attention, message, actions, paidActions, paidPlans
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        itemID = try c.decodeIfPresent(String.self, forKey: .itemID)
        title = try c.decode(String.self, forKey: .title)
        site = try c.decodeIfPresent(String.self, forKey: .site)
        state = try c.decode(State.self, forKey: .state)
        stage = try c.decode(RemoteStage.self, forKey: .stage)
        progress = try c.decodeIfPresent(Double.self, forKey: .progress)
        remainingSeconds = try c.decodeIfPresent(Double.self, forKey: .remainingSeconds)
        attention = try c.decodeIfPresent(Attention.self, forKey: .attention)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        actions = try c.decodeIfPresent(Set<Action>.self, forKey: .actions) ?? []
        paidActions = try c.decodeIfPresent(Set<Action>.self, forKey: .paidActions) ?? []
        paidPlans = try c.decodeIfPresent([PaidPlan].self, forKey: .paidPlans) ?? []
    }
}

public struct ControlRequest: Codable, Equatable, Sendable {
    public var taskID: String
    public var action: RemoteTask.Action
    /// Set only after the phone showed that this action costs money and the
    /// person said yes with an explicit action. A `confirmPaid` for a task
    /// that shows a plan must carry that plan (`init(taskID:confirming:)`).
    public var paidStepsConfirmed: Bool
    /// The task's `paidPlan(for:)` the person saw and said yes to. If the
    /// Mac would now pay for more, or pay someone else, it refuses and the
    /// phone asks again.
    public var confirmedPaidSteps: [AddPreview.PaidStep]
    public var confirmedPaidService: String?

    public init(
        taskID: String, action: RemoteTask.Action, paidStepsConfirmed: Bool = false,
        confirmedPaidSteps: [AddPreview.PaidStep] = [], confirmedPaidService: String? = nil
    ) {
        self.taskID = taskID
        self.action = action
        self.paidStepsConfirmed = paidStepsConfirmed
        self.confirmedPaidSteps = confirmedPaidSteps
        self.confirmedPaidService = confirmedPaidService
    }

    /// The request that says yes to exactly this plan.
    public init(taskID: String, confirming plan: RemoteTask.PaidPlan) {
        self.init(taskID: taskID, action: plan.action, paidStepsConfirmed: true,
                  confirmedPaidSteps: plan.steps, confirmedPaidService: plan.service)
    }

    private enum CodingKeys: String, CodingKey { case taskID, action, paidStepsConfirmed, confirmedPaidSteps, confirmedPaidService }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskID = try c.decode(String.self, forKey: .taskID)
        action = try c.decode(RemoteTask.Action.self, forKey: .action)
        paidStepsConfirmed = try c.decodeIfPresent(Bool.self, forKey: .paidStepsConfirmed) ?? false
        confirmedPaidSteps = try c.decodeIfPresent([AddPreview.PaidStep].self, forKey: .confirmedPaidSteps) ?? []
        confirmedPaidService = try c.decodeIfPresent(String.self, forKey: .confirmedPaidService)
    }

    /// True when this request said yes to everything `plan` would pay for.
    public func covers(_ plan: RemoteTask.PaidPlan) -> Bool {
        paidStepsConfirmed
            && Set(plan.steps).isSubset(of: Set(confirmedPaidSteps))
            && (plan.service == nil || plan.service == confirmedPaidService)
    }
}

// MARK: - Adding links

public struct AddRequest: Codable, Equatable, Sendable {
    public enum Output: String, Codable, Sendable, CaseIterable {
        case videoOnly, subtitleFile, burnIn
    }

    public var links: [String]
    public var output: Output
    /// nil: no translation.
    public var targetLanguage: String?
    /// The Mac's `DownloadResolution` raw values: "best", "2160p", "1440p",
    /// "1080p", "720p"; nil keeps the Mac's choice.
    public var resolution: String?
    public var screenText: Bool
    public var glosses: Bool
    /// Set only after the phone showed the paid steps from `previewAdd` and
    /// the person confirmed them with an explicit action.
    public var paidStepsConfirmed: Bool
    /// The paid steps the person saw and confirmed. If the Mac would now pay
    /// for more (its settings changed), the add is refused and the phone asks
    /// again.
    public var confirmedPaidSteps: [AddPreview.PaidStep]
    /// Who the person saw would be paid (`AddPreview.paidService`).
    public var confirmedPaidService: String?

    public init(
        links: [String], output: Output, targetLanguage: String?, resolution: String? = nil,
        screenText: Bool = false, glosses: Bool = false, paidStepsConfirmed: Bool = false,
        confirmedPaidSteps: [AddPreview.PaidStep] = [], confirmedPaidService: String? = nil
    ) {
        self.links = links
        self.output = output
        self.targetLanguage = targetLanguage
        self.resolution = resolution
        self.screenText = screenText
        self.glosses = glosses
        self.paidStepsConfirmed = paidStepsConfirmed
        self.confirmedPaidSteps = confirmedPaidSteps
        self.confirmedPaidService = confirmedPaidService
    }

    /// True when this add said yes to everything `preview` would pay for.
    public func covers(_ preview: AddPreview) -> Bool {
        preview.paidSteps.isEmpty
            || paidStepsConfirmed
            && Set(preview.paidSteps).isSubset(of: Set(confirmedPaidSteps))
            && (preview.paidService == nil || preview.paidService == confirmedPaidService)
    }

    private enum CodingKeys: String, CodingKey {
        case links, output, targetLanguage, resolution, screenText, glosses, paidStepsConfirmed, confirmedPaidSteps, confirmedPaidService
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        links = try c.decode([String].self, forKey: .links)
        output = try c.decode(Output.self, forKey: .output)
        targetLanguage = try c.decodeIfPresent(String.self, forKey: .targetLanguage)
        resolution = try c.decodeIfPresent(String.self, forKey: .resolution)
        screenText = try c.decodeIfPresent(Bool.self, forKey: .screenText) ?? false
        glosses = try c.decodeIfPresent(Bool.self, forKey: .glosses) ?? false
        paidStepsConfirmed = try c.decodeIfPresent(Bool.self, forKey: .paidStepsConfirmed) ?? false
        confirmedPaidSteps = try c.decodeIfPresent([AddPreview.PaidStep].self, forKey: .confirmedPaidSteps) ?? []
        confirmedPaidService = try c.decodeIfPresent(String.self, forKey: .confirmedPaidService)
    }
}

/// What the phone's add sheet starts from: the choices the Mac remembers
/// from its own add popover, and what it can offer.
public struct AddOptions: Codable, Equatable, Sendable {
    public struct Language: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var code: String
        /// In the Mac's interface language, e.g. "简体中文".
        public var name: String
        public var id: String { code }
        public init(code: String, name: String) {
            self.code = code
            self.name = name
        }
    }

    /// Links are empty; the rest is the Mac's remembered choice.
    public var defaults: AddRequest
    /// Languages subtitles can be translated into.
    public var languages: [Language]
    /// Raw values as in `AddRequest.resolution`, best first.
    public var resolutions: [String]
    /// False when translation is not set up on the Mac yet; the phone then
    /// offers only the video.
    public var canTranslate: Bool
    /// The paid service translation would use, e.g. "DeepSeek"; nil when it
    /// is free (Apple Translation).
    public var translationService: String?

    public init(defaults: AddRequest, languages: [Language], resolutions: [String], canTranslate: Bool, translationService: String?) {
        self.defaults = defaults
        self.languages = languages
        self.resolutions = resolutions
        self.canTranslate = canTranslate
        self.translationService = translationService
    }
}

public struct AddPreview: Codable, Equatable, Sendable {
    public enum PaidStep: String, Codable, Sendable {
        case translation, cloudRecognition, screenText
        /// Word notes, written by a paid model.
        case glosses
    }

    /// Links the host will take, normalised and de-duplicated.
    public var links: [String]
    /// Links it will not take, with one sentence each.
    public var rejected: [Rejection]
    /// Steps that cost money with the Mac's current settings.
    public var paidSteps: [PaidStep]
    /// Which service, e.g. "DeepSeek"; nil when nothing is paid.
    public var paidService: String?

    public init(links: [String], rejected: [Rejection] = [], paidSteps: [PaidStep] = [], paidService: String? = nil) {
        self.links = links
        self.rejected = rejected
        self.paidSteps = paidSteps
        self.paidService = paidService
    }
}

public struct Rejection: Codable, Equatable, Hashable, Sendable {
    public var link: String
    public var reason: String
    public init(link: String, reason: String) {
        self.link = link
        self.reason = reason
    }
}

public struct AddReply: Codable, Equatable, Sendable {
    /// Links the Mac accepted into its add queue. They show up as tasks in
    /// the next `tasks` event; there are no task ids yet at this point.
    public var started: [String]
    public var rejected: [Rejection]
    public init(started: [String], rejected: [Rejection] = []) {
        self.started = started
        self.rejected = rejected
    }
}
