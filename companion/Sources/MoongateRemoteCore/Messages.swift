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
    case summary(itemID: String)
    case minutes(itemID: String, action: SummaryAction)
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
    /// What the Mac's 重新处理 sheet would open with for one video.
    /// Needs `HostCapability.reprocess`.
    case reprocessOptions(itemID: String)
    /// Processes a finished video again, as the Mac's 重新处理 sheet does.
    /// Answered with a `ReprocessReply`, or `needsPaidConfirmation` with the
    /// paid steps in the failure (`RemoteFailure.paidSteps`).
    case reprocess(RemoteReprocessRequest)
    /// Where the Mac's local channel listens and its key (`LanTicket`), to
    /// read files over the local network. A Mac without one fails it as
    /// a request it cannot read; the phone then reads over iroh.
    case lan
    case removeItem(RemoveItemRequest)
    /// Only this request is framed. Wait for the host's byteCount before sending raw bytes and FIN.
    case upload(UploadRequest)
}

public struct Hello: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var appVersion: String
    public var deviceName: String
    public var deviceModel: String
    /// Codecs this device decodes, so the host can tell which files need a
    /// playback copy for it.
    public var decoders: Set<VideoCodec>
    /// The `HostCapability` names this phone can read. nil from a phone
    /// built before the field: it knows `HostCapability.firstRelease` only,
    /// and a reply naming anything else would not decode there. Strings, so
    /// a Mac reads a newer phone's list too.
    public var knownCapabilities: [String]?

    public init(
        protocolVersion: Int = RemoteProtocol.version, appVersion: String, deviceName: String, deviceModel: String,
        decoders: Set<VideoCodec>, knownCapabilities: [String]? = HostCapability.allCases.map(\.rawValue)
    ) {
        self.protocolVersion = protocolVersion
        self.appVersion = appVersion
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.decoders = decoders
        self.knownCapabilities = knownCapabilities
    }

    /// What of `offered` this phone can be told about.
    public func understood(_ offered: Set<HostCapability>) -> Set<HostCapability> {
        let known = knownCapabilities.map { Set($0.compactMap(HostCapability.init(rawValue:))) } ?? HostCapability.firstRelease
        return offered.intersection(known)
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

    private enum CodingKeys: String, CodingKey { case protocolVersion, hostName, hostVersion, capabilities, paired }

    /// A capability this phone does not know is left out, not a failure: a
    /// newer Mac may offer more than it can use.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try c.decode(Int.self, forKey: .protocolVersion)
        hostName = try c.decode(String.self, forKey: .hostName)
        hostVersion = try c.decode(String.self, forKey: .hostVersion)
        let names = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        capabilities = Set(names.compactMap(HostCapability.init(rawValue:)))
        paired = try c.decode(Bool.self, forKey: .paired)
    }
}

/// What a host offers. The phone hides what is missing instead of showing
/// controls that would fail.
public enum HostCapability: String, Codable, Sendable, CaseIterable {
    case library, subtitles, covers, events, add, control, summary, minutes
    /// 重新处理 from the phone (`reprocessOptions`, `reprocess`).
    case reprocess
    case removeItem, upload

    /// What the first phone app knows. Its reply decoding fails on any
    /// other name, so a phone that does not list what it knows is told
    /// about these only.
    public static let firstRelease: Set<HostCapability> = [.library, .subtitles, .covers, .events, .add, .control]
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
    /// The range the host actually opened. Older hosts omit it.
    public var fileRange: FileRange?

    public struct FileRange: Codable, Equatable, Sendable {
        public let fileID: String
        public let offset: Int64

        public init(fileID: String, offset: Int64) {
            self.fileID = fileID
            self.offset = offset
        }
    }

    public init(ok: Bool, failure: RemoteFailure? = nil, byteCount: Int64? = nil, totalSize: Int64? = nil, contentType: String? = nil, fileRange: FileRange? = nil) {
        self.ok = ok
        self.failure = failure
        self.byteCount = byteCount
        self.totalSize = totalSize
        self.contentType = contentType
        self.fileRange = fileRange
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
    /// With `needsPaidConfirmation` for a `reprocess`: what the run would pay
    /// for now, so the phone can show it before asking. nil otherwise, and
    /// from a Mac older than the field.
    public var paidSteps: [AddPreview.PaidStep]?
    /// Who would be paid, e.g. "DeepSeek"; nil when the Mac cannot name it.
    public var paidService: String?

    public init(_ code: Code, _ message: String, paidSteps: [AddPreview.PaidStep]? = nil, paidService: String? = nil) {
        self.code = code
        self.message = message
        self.paidSteps = paidSteps
        self.paidService = paidService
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
    /// The web page it was downloaded from, for 拷贝链接; nil for a video
    /// imported from the Mac, and from a Mac older than this field.
    public var sourceURL: URL?
    /// The Mac would offer 重新处理 for it now: nothing is working on it and
    /// its version has a video. nil from a Mac older than this field.
    public var canReprocess: Bool?

    public init(
        id: String, title: String, site: String? = nil, addedAt: Date, updatedAt: Date,
        isPinned: Bool = false, tags: [String] = [], duration: Double? = nil, state: State = .ready,
        stage: RemoteStage? = nil, progress: Double? = nil, files: [RemoteFile] = [],
        subtitleTracks: [RemoteSubtitleTrack] = [], hasScreenText: Bool = false, coverRevision: String? = nil,
        sourceURL: URL? = nil, canReprocess: Bool? = nil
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
        self.sourceURL = sourceURL
        self.canReprocess = canReprocess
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

/// A translated label, already placed by the Mac. The frame is relative
/// to the whole video, with a top-left origin. Never transmit source OCR.
public struct RemoteScreenLabel: Codable, Equatable, Hashable, Sendable {
    public let start, end, x, y, width, height: Double
    public let text: String

    public init(start: Double, end: Double, x: Double, y: Double, width: Double, height: Double, text: String) {
        self.start = start
        self.end = end
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.text = text
    }

    public func visible(at time: Double) -> Bool {
        start <= time && time < end && width > 0 && height > 0 &&
            width <= 1 && height <= 1 && (0...1).contains(x) && (0...1).contains(y) && !text.isEmpty
    }
}

public struct RemoteSubtitles: Codable, Equatable, Sendable {
    public var originalLanguage: String?
    public var targetLanguage: String?
    /// Sorted by start.
    public var cues: [RemoteCue]

    /// The second unambiguous appearance in this whole track, not numeric ID order.
    public var secondVoice: Int? { TranscriptSpeakerLanes(cues: cues).second }

    /// Nil for an older host/cache. An empty list means the Mac found no displayable labels.
    public var screenLabels: [RemoteScreenLabel]?

    public init(originalLanguage: String?, targetLanguage: String?, cues: [RemoteCue], screenLabels: [RemoteScreenLabel]? = nil) {
        self.screenLabels = screenLabels
        self.originalLanguage = originalLanguage
        self.targetLanguage = targetLanguage
        self.cues = cues.sorted { $0.start < $1.start }
    }
}

public struct RemoteCue: Codable, Equatable, Hashable, Sendable {
    public var voice: Int?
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

    /// Confirm only the displayed steps that remain selected. An optional
    /// step must leave both the job configuration and the cost approval.
    public func confirming(_ steps: [AddPreview.PaidStep], service: String?, excluding omitted: Set<AddPreview.PaidStep>) -> Self {
        var request = self
        let declined = omitted.intersection(steps).filter { $0.isOptionalForAdd }
        if declined.contains(.screenText) { request.screenText = false }
        if declined.contains(.glosses) { request.glosses = false }
        request.confirmedPaidSteps = steps.filter { !declined.contains($0) }
        request.paidStepsConfirmed = !request.confirmedPaidSteps.isEmpty
        request.confirmedPaidService = request.paidStepsConfirmed ? service : nil
        return request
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

        public var isOptionalForAdd: Bool {
            switch self {
            case .screenText, .glosses: true
            case .translation, .cloudRecognition: false
            }
        }
    }

    /// Legacy aggregate: accepted links plus links already in this Mac's queue.
    public var links: [String]
    /// Links it will not take, with one sentence each.
    public var rejected: [Rejection]
    /// Steps that cost money for the accepted *new* candidates.
    public var paidSteps: [PaidStep]
    /// Which service, e.g. "DeepSeek"; nil when nothing is paid.
    public var paidService: String?
    /// Exact no-op links at preview time. Older Macs omit this field.
    public var alreadyQueued: [String]?

    public init(links: [String], rejected: [Rejection] = [], paidSteps: [PaidStep] = [],
                paidService: String? = nil, alreadyQueued: [String]? = nil) {
        self.links = links
        self.rejected = rejected
        self.paidSteps = paidSteps
        self.paidService = paidService
        self.alreadyQueued = alreadyQueued
    }

    public var queuedLinks: Set<String> {
        Set(alreadyQueued ?? []).intersection(links)
    }

    public var linksNeedingSubmission: [String] {
        let queued = queuedLinks
        return links.filter { !queued.contains($0) }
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
    public struct Admission: Codable, Equatable, Sendable {
        public enum Disposition: String, Codable, Sendable { case added, retried, alreadyQueued, pendingResolution }
        public let link: String
        public let disposition: Disposition

        public init(link: String, disposition: Disposition) {
            self.link = link
            self.disposition = disposition
        }
    }

    public enum Outcome: Equatable, Sendable {
        case admitted(Admission.Disposition)
        case rejected(String)
        case unknown
    }

    /// Legacy receipt. Older peers counted duplicates here too, so this list
    /// alone never proves that any new task was queued.
    public var started: [String]
    public var rejected: [Rejection]
    /// The Mac's exact queue result, absent on older Macs. No task IDs yet.
    public var admissions: [Admission]?

    public init(started: [String], rejected: [Rejection] = [], admissions: [Admission]? = nil) {
        self.started = started
        self.rejected = rejected
        self.admissions = admissions
    }

    public func outcome(for link: String) -> Outcome {
        if let rejection = rejected.first(where: { $0.link == link }) { return .rejected(rejection.reason) }
        let matches = admissions?.filter { $0.link == link } ?? []
        guard matches.count == 1, let admission = matches.first,
              started.lazy.filter({ $0 == link }).prefix(2).count == 1 else { return .unknown }
        return .admitted(admission.disposition)
    }

    /// Only an entirely confirmed start can replace the form with the normal
    /// success feedback. For mixed, old, or partial replies show the receipt.
    public func confirmedWholeSubmission(_ links: [String]) -> Bool {
        guard !links.isEmpty, rejected.isEmpty, let admissions,
              admissions.count == links.count, Set(admissions.map(\.link)) == Set(links),
              started.count == links.count, Set(started) == Set(links) else { return false }
        return links.allSatisfy {
            switch outcome(for: $0) {
            case .admitted(.added), .admitted(.retried): true
            default: false
            }
        }
    }
}

// MARK: - Processing again

/// A new pass over a finished video, with the choices of the Mac's 重新处理
/// sheet and nothing else. Each optional choice left nil keeps what the
/// video has. The Mac keeps the earlier result and makes a new version.
public struct RemoteReprocessRequest: Codable, Equatable, Hashable, Sendable {
    /// The sheet's 输出格式, as the Mac names its choices.
    public enum Format: String, Codable, Sendable, CaseIterable {
        case automatic, original, mp4H264, mp4H265, mkv
    }

    /// 字幕样式 of burned translated subtitles.
    public enum Style: String, Codable, Sendable, CaseIterable {
        case bilingual
        /// The Mac's "只有译文".
        case translationOnly
    }

    /// 字幕识别.
    public enum Recognition: String, Codable, Sendable, CaseIterable {
        case automatic, local, cloud
    }

    public var itemID: String
    /// 只要视频, 字幕文件 or 字幕压进画面.
    public var output: AddRequest.Output
    /// nil: no translation.
    public var targetLanguage: String?
    /// Raw values as in `AddRequest.resolution`; nil keeps the quality the
    /// video has (保持当前画质).
    public var resolution: String?
    public var format: Format?
    public var subtitleStyle: Style?
    public var recognition: Recognition?
    /// Set only after the phone showed the paid steps the Mac named in its
    /// `needsPaidConfirmation` and the person said yes with an explicit action.
    public var paidStepsConfirmed: Bool
    /// The steps the person saw. If the Mac would now pay for more, it refuses
    /// and names them again.
    public var confirmedPaidSteps: [AddPreview.PaidStep]
    public var confirmedPaidService: String?

    public init(
        itemID: String, output: AddRequest.Output, targetLanguage: String?, resolution: String? = nil,
        format: Format? = nil, subtitleStyle: Style? = nil, recognition: Recognition? = nil,
        paidStepsConfirmed: Bool = false, confirmedPaidSteps: [AddPreview.PaidStep] = [], confirmedPaidService: String? = nil
    ) {
        self.itemID = itemID
        self.output = output
        self.targetLanguage = targetLanguage
        self.resolution = resolution
        self.format = format
        self.subtitleStyle = subtitleStyle
        self.recognition = recognition
        self.paidStepsConfirmed = paidStepsConfirmed
        self.confirmedPaidSteps = confirmedPaidSteps
        self.confirmedPaidService = confirmedPaidService
    }

    /// The same choices, saying yes to exactly these paid steps.
    public func confirming(steps: [AddPreview.PaidStep], service: String?) -> RemoteReprocessRequest {
        var request = self
        request.paidStepsConfirmed = true
        request.confirmedPaidSteps = steps
        request.confirmedPaidService = service
        return request
    }

    /// The choices alone, without any yes to a payment.
    public var choices: RemoteReprocessRequest {
        var request = self
        request.paidStepsConfirmed = false
        request.confirmedPaidSteps = []
        request.confirmedPaidService = nil
        return request
    }

    /// True when this request said yes to every step of a run that pays for
    /// `steps` through `service`.
    public func covers(steps: [AddPreview.PaidStep], service: String?) -> Bool {
        steps.isEmpty
            || paidStepsConfirmed
            && Set(steps).isSubset(of: Set(confirmedPaidSteps))
            && (service == nil || service == confirmedPaidService)
    }

    private enum CodingKeys: String, CodingKey {
        case itemID, output, targetLanguage, resolution, format, subtitleStyle, recognition
        case paidStepsConfirmed, confirmedPaidSteps, confirmedPaidService
    }

    /// A choice this side does not know reads as "keep what the video has".
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemID = try c.decode(String.self, forKey: .itemID)
        output = try c.decode(AddRequest.Output.self, forKey: .output)
        targetLanguage = try c.decodeIfPresent(String.self, forKey: .targetLanguage)
        resolution = try c.decodeIfPresent(String.self, forKey: .resolution)
        format = try c.decodeIfPresent(String.self, forKey: .format).flatMap(Format.init(rawValue:))
        subtitleStyle = try c.decodeIfPresent(String.self, forKey: .subtitleStyle).flatMap(Style.init(rawValue:))
        recognition = try c.decodeIfPresent(String.self, forKey: .recognition).flatMap(Recognition.init(rawValue:))
        paidStepsConfirmed = try c.decodeIfPresent(Bool.self, forKey: .paidStepsConfirmed) ?? false
        confirmedPaidSteps = try c.decodeIfPresent([AddPreview.PaidStep].self, forKey: .confirmedPaidSteps) ?? []
        confirmedPaidService = try c.decodeIfPresent(String.self, forKey: .confirmedPaidService)
    }
}

/// What the phone's 重新处理 sheet opens with: the video's own choices, as
/// the Mac's sheet reads them, and what each menu offers.
public struct RemoteReprocessOptions: Codable, Equatable, Sendable {
    /// The video's choices now; every optional choice is filled in.
    public var current: RemoteReprocessRequest
    /// Languages to translate into, the current one included.
    public var languages: [AddOptions.Language]
    /// Raw values as in `AddRequest.resolution`, best first.
    public var resolutions: [String]
    /// The video has one exact format rather than a resolution, so 画质 also
    /// offers 保持当前画质 (`resolution` nil).
    public var keepsCurrentQuality: Bool
    public var formats: [RemoteReprocessRequest.Format]
    /// A subtitle file without translation can be chosen: only for a video
    /// that already is one, as on the Mac.
    public var offersUntranslatedFile: Bool

    public init(
        current: RemoteReprocessRequest, languages: [AddOptions.Language], resolutions: [String],
        keepsCurrentQuality: Bool, formats: [RemoteReprocessRequest.Format] = RemoteReprocessRequest.Format.allCases,
        offersUntranslatedFile: Bool
    ) {
        self.current = current
        self.languages = languages
        self.resolutions = resolutions
        self.keepsCurrentQuality = keepsCurrentQuality
        self.formats = formats
        self.offersUntranslatedFile = offersUntranslatedFile
    }

    private enum CodingKeys: String, CodingKey {
        case current, languages, resolutions, keepsCurrentQuality, formats, offersUntranslatedFile
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        current = try c.decode(RemoteReprocessRequest.self, forKey: .current)
        languages = try c.decodeIfPresent([AddOptions.Language].self, forKey: .languages) ?? []
        resolutions = try c.decodeIfPresent([String].self, forKey: .resolutions) ?? []
        keepsCurrentQuality = try c.decodeIfPresent(Bool.self, forKey: .keepsCurrentQuality) ?? false
        // A format a newer Mac offers and this phone cannot name is left out.
        formats = (try c.decodeIfPresent([String].self, forKey: .formats) ?? [])
            .compactMap(RemoteReprocessRequest.Format.init(rawValue:))
        offersUntranslatedFile = try c.decodeIfPresent(Bool.self, forKey: .offersUntranslatedFile) ?? false
    }
}

public struct ReprocessReply: Codable, Equatable, Sendable {
    /// The video the Mac started on. The task shows up in the next `tasks`
    /// event; there is no task id yet at this point.
    public var itemID: String
    public init(itemID: String) { self.itemID = itemID }
}

/// A read-only view of a summary saved on the Mac. Times refer to this
/// version's subtitle clock. Neither file paths nor credentials travel.
public struct RemoteSummary: Codable, Equatable, Sendable {
    public struct Relation: Codable, Equatable, Sendable {
        public let from: String
        public let label: String
        public let to: String
        public let evidence: CueReference?
        public init(from: String, label: String, to: String, evidence: CueReference? = nil) {
            self.from = from
            self.label = label
            self.to = to
            self.evidence = evidence
        }
    }

    public struct Paragraph: Codable, Equatable, Sendable {
        public let kind: String
        public let text: String
        public let seconds: Double
        public let evidence: CueReference?
        public init(kind: String, text: String, seconds: Double, evidence: CueReference? = nil) {
            self.kind = kind
            self.text = text
            self.seconds = seconds
            self.evidence = evidence
        }
    }

    public struct Chapter: Codable, Equatable, Sendable {
        public let title: String
        public let lead: String
        public let seconds: Double
        public let jpeg: Data
        public let frameSeconds: Double
        public let paragraphs: [Paragraph]
        public let relations: [Relation]
        public let evidence: CueReference?
        /// A requested frame's subtitle cue, not proof that any picture exists.
        public let pictureCue: CueReference?
        public init(title: String, lead: String, seconds: Double, jpeg: Data, frameSeconds: Double,
                    paragraphs: [Paragraph], relations: [Relation], evidence: CueReference? = nil,
                    pictureCue: CueReference? = nil) {
            self.title = title
            self.lead = lead
            self.seconds = seconds
            self.jpeg = jpeg
            self.frameSeconds = frameSeconds
            self.paragraphs = paragraphs
            self.relations = relations
            self.evidence = evidence
            self.pictureCue = pictureCue
        }
    }

    public let cueCount: Int
    public let overview: String
    public let relations: [Relation]
    public let chapters: [Chapter]
    /// Revision of the exact ordered existing subtitle edition used by citations.
    /// Missing on legacy notes. This is never evidence of a video or capture.
    public let sourceRevision: String?
    public init(cueCount: Int, overview: String, relations: [Relation], chapters: [Chapter], sourceRevision: String? = nil) {
        self.cueCount = cueCount
        self.overview = overview
        self.relations = relations
        self.chapters = chapters
        self.sourceRevision = sourceRevision
    }
}

/// A phone may expose the same task from its list and detail screen.
public struct RemoteControlFlights: Sendable {
    private struct Key: Hashable, Sendable { let host: String; let task: String }
    private var active: Set<Key> = []
    public init() {}

    public mutating func begin(host: String, task: String) -> Bool {
        active.insert(Key(host: host, task: task)).inserted
    }

    public mutating func end(host: String, task: String) {
        active.remove(Key(host: host, task: task))
    }
}
