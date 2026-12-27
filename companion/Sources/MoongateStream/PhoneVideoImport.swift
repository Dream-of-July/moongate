import Foundation
import MoongateRemoteCore
import Observation

public enum PhoneImportLocation: String, CaseIterable, Sendable {
    case automatic, mac, phone, cloud

    public var title: String {
        switch self {
        case .automatic: "自动"
        case .mac: "Mac"
        case .phone: "这台 iPhone"
        case .cloud: "云端语音识别"
        }
    }
}

public enum PhoneUploadTarget: Equatable, Sendable {
    case offline, unsupported, ready(SaveToPhone.PairingGeneration)
}

public struct PhoneImportTranslation: Sendable {
    public let endpoint: SubtitleEndpoint
    public let revision: UUID?
    let translate: @Sendable (String) async throws -> String

    public init(endpoint: SubtitleEndpoint, revision: UUID?, translate: @escaping @Sendable (String) async throws -> String) {
        self.endpoint = endpoint
        self.revision = revision
        self.translate = translate
    }
}

@MainActor public protocol PhoneImportHost: AnyObject {
    func copyVideo(_ source: URL, progress: @MainActor @Sendable (PhoneVideoCopy.Progress) -> Void) async throws -> ImportedVideo
    var uploadPairing: SaveToPhone.PairingGeneration? { get }
    var uploadTarget: PhoneUploadTarget { get }
    func upload(_ video: ImportedVideo, requestID: UUID, approval: PhoneVideoImport.MacApproval?,
                progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> UploadReply
    func transcribeLocally(_ id: String, progress: @escaping @MainActor (Double) -> Void) async throws
    var cloudSpeech: PhoneCloudSpeech? { get }
    func translationService(_ service: StreamTranslation) -> PhoneImportTranslation?
    func transcript(_ video: ImportedVideo) throws -> RemoteSubtitles?
    func save(_ transcript: RemoteSubtitles, for video: ImportedVideo, replacing: RemoteSubtitles?) throws
}

@MainActor @Observable
public final class PhoneVideoImport {
    public struct MacApproval: Equatable, Sendable {
        public let steps: [AddPreview.PaidStep]
        public let service: String?
    }

    /// A one-use challenge, never a stored preference. Even identical-looking
    /// prompts for another video or a later retry have different identities.
    public struct Offer: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case mac(MacApproval)
            case speech(PhoneSpeechEndpoint, revision: UUID)
            case translation(SubtitleEndpoint, revision: UUID?)
        }
        public let id = UUID()
        public let kind: Kind
        public var message: String {
            switch kind {
            case .mac(let plan):
                "Mac 将使用\(plan.service ?? "所选服务")，以下步骤可能产生费用。"
            case .speech(let endpoint, _):
                "将把这个视频的音频分段发送到 \(endpoint.url.absoluteString)（\(endpoint.model)）进行语音识别，可能产生费用。不发送画面、视频文件或文件名。"
            case .translation(let endpoint, _):
                "将把字幕文本发送到 \(endpoint.origin)（\(endpoint.model)）翻译，可能产生费用。"
            }
        }
    }

    public enum State: Equatable, Sendable {
        case idle, copying(Double), validating, uploading(Double), waitingForMac
        case needsConfirmation(Offer)
        case transcribing(Double), extracting(Double), recognizing(Double), translating(Double)
        case sentToMac(UploadReply), completed, failed(PhoneImportError), cancelled
    }

    public private(set) var state: State = .idle
    public private(set) var video: ImportedVideo?
    public private(set) var route: PhoneImportLocation?
    public private(set) var busy = false
    /// The picked file's name, known before there is a copy to show.
    public private(set) var title = ""
    /// Changes with every new pick, so a screen can tell one import from the next.
    public private(set) var run = UUID()
    public var location: PhoneImportLocation {
        didSet { defaults.set(location.rawValue, forKey: Self.preference) }
    }
    public var canRetry: Bool {
        guard !busy else { return false }
        switch state {
        case .failed, .cancelled: return true
        default: return false
        }
    }

    /// Kept here, nothing transcribed, and no Mac that may already have it.
    public var canRelocate: Bool { canRetry && video != nil && original == nil && !awaitingReceipt }

    private static let preference = "phone.video.import.location"
    private let defaults: UserDefaults
    private let runtime: SubtitleTranslationRuntime
    private weak var host: (any PhoneImportHost)?
    private var source: URL?
    private var choice: PhoneImportLocation = .automatic
    private var translation: StreamTranslation = .automatic
    private var requestID = UUID()
    private var generation: SaveToPhone.PairingGeneration?
    private var uploadAttempt: UUID?
    private var awaitingReceipt = false
    private var original: RemoteSubtitles?
    /// Windows this video's approved service has already answered, so a retry
    /// after a dropped connection sends only the rest.
    private var heard: (service: Offer.Kind, windows: [Double: [RemoteCue]])?
    @ObservationIgnored private(set) var worker: Task<Void, Never>?

    public init(host: any PhoneImportHost, defaults: UserDefaults = .standard,
                runtime: SubtitleTranslationRuntime = .installed(lowLatency: false)) {
        self.host = host
        self.defaults = defaults
        self.runtime = runtime
        location = defaults.string(forKey: Self.preference).flatMap(PhoneImportLocation.init(rawValue:)) ?? .automatic
    }

    public func start(_ source: URL, translation: StreamTranslation = .automatic) {
        guard !busy else { return }
        self.source = source
        state = .copying(0)
        title = source.deletingPathExtension().lastPathComponent
        run = UUID()
        video = nil
        original = nil
        heard = nil
        self.translation = translation
        choice = location
        route = nil
        generation = host?.uploadPairing
        awaitingReceipt = false
        requestID = UUID()
        proceed()
    }

    public func retry() {
        guard canRetry else { return }
        proceed()
    }

    /// A deliberate new destination for an already kept video, e.g. after
    /// pairing a different Mac. Never reinterpret a retry or a lost receipt.
    public func retry(at destination: PhoneImportLocation) {
        guard canRelocate else { return }
        // This video only: the choice for the next one stays as it was.
        choice = destination
        generation = host?.uploadPairing
        requestID = UUID()
        proceed()
    }

    public func confirm(_ offer: Offer) {
        guard !busy, state == .needsConfirmation(offer) else { return }
        proceed(offer.kind)
    }

    /// Takes a finished import off the list. The video and its subtitles stay.
    public func clear() {
        guard !busy else { return }
        if case .needsConfirmation = state { return }
        source = nil
        state = .idle
    }

    public func cancel() {
        if busy { worker?.cancel() }
        else if case .needsConfirmation = state { state = .cancelled }
    }

    private func proceed(_ approval: Offer.Kind? = nil) {
        guard let host else { return }
        busy = true
        worker = Task {
            defer { busy = false; worker = nil }
            do {
                try Task.checkCancellation()
                if let source, video == nil {
                    state = .copying(0)
                    video = try await host.copyVideo(source) { step in
                        switch step {
                        case .copying(let fraction): self.state = .copying(fraction)
                        case .validating: self.state = .validating
                        }
                    }
                    self.source = nil
                }
                try Task.checkCancellation()
                guard let video else { throw PhoneImportError.unreadable }
                try await process(video, host: host, approval: approval)
            } catch {
                if Task.isCancelled || error is CancellationError { state = .cancelled }
                else if let failure = error as? RemoteFailure { state = .failed(.message(failure.message)) }
                else { state = .failed(error as? PhoneImportError ?? .save) }
            }
        }
    }

    private func process(_ video: ImportedVideo, host: any PhoneImportHost, approval: Offer.Kind?) async throws {
        guard video.isCurrent else { throw PhoneImportError.changed }
        let saved = try host.transcript(video)
        if let original {
            guard saved == original else { throw PhoneImportError.changed }
            try await translate(original, video: video, host: host, approval: approval)
            return
        }
        guard saved == nil else { throw PhoneImportError.changed }
        if choice == .mac || choice == .automatic {
            let sent = Progress(totalUnitCount: 1)
            do {
                route = .mac
                switch host.uploadTarget {
                case .offline: throw PhoneImportError.offline
                case .unsupported: throw PhoneImportError.unsupported
                case .ready(let current):
                    guard generation == current else { throw PhoneImportError.pairingChanged }
                }
                let plan: MacApproval?
                if case .mac(let confirmed) = approval { plan = confirmed } else { plan = nil }
                let active = UUID()
                uploadAttempt = active
                defer { uploadAttempt = nil }
                state = .uploading(0)
                let reply = try await host.upload(video, requestID: requestID, approval: plan) { [weak self] bytes, total in
                    if total > 0, bytes == total { sent.completedUnitCount = 1 }
                    Task { @MainActor in
                        guard let self, self.uploadAttempt == active, case .uploading(let last) = self.state,
                              total > 0, bytes >= 0, bytes <= total else { return }
                        self.state = bytes == total ? .waitingForMac : .uploading(max(last, Double(bytes) / Double(total)))
                    }
                }
                guard !reply.itemID.isEmpty else { throw PhoneImportError.receipt }
                state = .sentToMac(reply)
                return
            } catch let failure as RemoteFailure where failure.code == .needsPaidConfirmation {
                try Task.checkCancellation()
                guard let steps = failure.paidSteps, !steps.isEmpty else { throw failure }
                state = .needsConfirmation(Offer(kind: .mac(.init(steps: steps, service: failure.paidService))))
                return
            } catch {
                let code = (error as? RemoteFailure)?.code
                let issue = error as? PhoneImportError
                // With the whole file, the Mac may be processing it whatever
                // went wrong next: the pairing ended, or it failed after
                // taking the video in. No second run starts from here.
                let unpaired = code == .notPaired || issue == .pairingChanged
                if issue == .receipt || sent.isFinished && (unpaired || code == .hostError) { awaitingReceipt = true }
                try Task.checkCancellation()
                if awaitingReceipt, unpaired { throw PhoneImportError.receiptLost }
                if awaitingReceipt, issue == .offline || issue == .unsupported { throw PhoneImportError.receipt }
                guard !awaitingReceipt else { throw error }
                guard choice == .automatic, issue == .offline || issue == .unsupported ||
                        code == .unsupported || code == .notPaired else { throw error }
            }
        }
        try Task.checkCancellation()
        if choice == .cloud {
            route = .cloud
            guard let service = host.cloudSpeech else { throw PhoneImportError.notConfigured }
            let offer = Offer.Kind.speech(service.endpoint, revision: service.revision)
            guard approval == offer else {
                state = .needsConfirmation(Offer(kind: offer))
                return
            }
            state = .extracting(0)
            if heard?.service != offer { heard = (offer, [:]) }
            let result = try await service.transcribe(video, heard: heard?.windows ?? [:], keep: {
                self.heard?.windows[$0] = $1
            }) { step in
                switch step {
                case .extracting(let fraction): self.state = .extracting(fraction)
                case .recognizing(let fraction): self.state = .recognizing(fraction)
                }
            }
            try Task.checkCancellation()
            try host.save(result, for: video, replacing: nil)
            heard = nil
        } else {
            route = .phone
            state = .transcribing(0)
            try await host.transcribeLocally(video.id) { [weak self] fraction in
                if case .transcribing = self?.state { self?.state = .transcribing(fraction) }
            }
        }
        guard let transcript = try host.transcript(video), !transcript.cues.isEmpty else { throw PhoneImportError.silence }
        original = transcript
        try Task.checkCancellation()
        try await translate(transcript, video: video, host: host, approval: nil)
    }

    private func translate(_ transcript: RemoteSubtitles, video: ImportedVideo,
                           host: any PhoneImportHost, approval: Offer.Kind?) async throws {
        guard translation != .original else { state = .completed; return }
        if let source = transcript.originalLanguage, Locale.Language(identifier: source).languageCode == .chinese {
            state = .completed
            return
        }
        var api: PhoneImportTranslation?
        if translation.isCloud {
            guard let service = host.translationService(translation), service.endpoint.service == translation else {
                throw PhoneImportError.message("请配置或解锁所选翻译服务，已保留原文。")
            }
            let offer = Offer.Kind.translation(service.endpoint, revision: service.revision)
            guard approval == offer else {
                state = .needsConfirmation(Offer(kind: offer))
                return
            }
            api = service
        }
        state = .translating(0)
        let result = try await ImportedSubtitleTranslation.run(transcript, choice: translation, api: api, runtime: runtime) {
            self.state = .translating($0)
        }
        try Task.checkCancellation()
        try host.save(result, for: video, replacing: transcript)
        state = .completed
    }
}
