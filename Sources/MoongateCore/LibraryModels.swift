import Foundation
import MoongateMobileCore

// MARK: - Tolerant decoding

/// An array element that may have been written by a newer version of the app.
/// Decoding it never fails, so one unreadable record cannot hide the others;
/// `LibraryStore` keeps the original record in the file.
private struct LossyElement<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

/// A persisted enum together with the raw value this version does not know.
private struct TolerantEnum<Value: RawRepresentable> where Value.RawValue == String {
    let value: Value
    let unknownRawValue: String?
}

private extension KeyedDecodingContainer {
    func decodeReadableElements<Value: Decodable>(
        _ type: Value.Type,
        forKey key: Key
    ) throws -> [Value] {
        try decodeIfPresent([LossyElement<Value>].self, forKey: key)?.compactMap(\.value) ?? []
    }

    /// Only an unknown string falls back. A missing or differently typed value
    /// still fails, which leaves the whole record untouched in the file.
    func decodeTolerantEnum<Value: RawRepresentable>(
        _ type: Value.Type,
        forKey key: Key,
        fallback: Value
    ) throws -> TolerantEnum<Value> where Value.RawValue == String {
        let rawValue = try decode(String.self, forKey: key)
        guard let value = Value(rawValue: rawValue) else {
            return TolerantEnum(value: fallback, unknownRawValue: rawValue)
        }
        return TolerantEnum(value: value, unknownRawValue: nil)
    }
}

// MARK: - Persisted library contracts

/// A safe, portable description of the source page. It deliberately omits
/// credentials, query values, and fragments so `library.json` is never a copy
/// of a browser session or API request.
public struct LibrarySourceDescriptor: Codable, Sendable, Equatable {
    public let urlString: String

    public init?(urlString: String) {
        guard var components = URLComponents(string: urlString),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              components.host != nil else {
            return nil
        }

        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil

        guard let safeURL = components.string else { return nil }
        self.urlString = safeURL
    }

    /// A privacy-sanitized source is only restartable when its path still
    /// identifies the media. For example, stripping `?v=` from YouTube's
    /// `/watch` URL intentionally leaves no safe identifier to replay.
    public var supportsRestart: Bool {
        guard let components = URLComponents(string: urlString) else { return false }
        let path = components.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path != "/" else { return false }
        let host = components.host?.lowercased() ?? ""
        if host == "youtube.com" || host.hasSuffix(".youtube.com") {
            return path.lowercased() != "/watch"
        }
        return true
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let storedURL: String
        if let keyed = try? decoder.container(keyedBy: CodingKeys.self) {
            storedURL = try keyed.decode(String.self, forKey: .urlString)
        } else {
            storedURL = try container.decode(String.self)
        }
        guard let descriptor = Self(urlString: storedURL) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "The library source URL is not a safe HTTP(S) URL."
            )
        }
        self = descriptor
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(urlString)
    }

    private enum CodingKeys: String, CodingKey {
        case urlString
    }
}

public enum LibraryArtifactRole: String, Codable, Sendable, Equatable, CaseIterable {
    case video
    case sourceSubtitle
    case translatedSubtitle
    case renderedVideo
    case thumbnail
    /// The aligned subtitle document (`*.subtitles.json`). Builds before M3
    /// read it as `.other` and keep the stored raw value.
    case subtitleDocument
    /// A file made afterwards from the clean original and the subtitles, such
    /// as a video with the subtitles burned in. It can be made again, so it is
    /// never the version's video: playback, reprocessing and "the last video"
    /// rule of older records only look at `.video` and `.renderedVideo`.
    /// Builds before M3b read it as `.other` and keep the stored raw value.
    case export
    /// On-screen text and term glosses (`*.screen.json`). Builds that do not
    /// know it read it as `.other` and keep the stored raw value.
    case screenText
    case other
}

extension LibraryArtifactRole {
    /// The role a finished task's file is recorded with, from its name alone.
    /// `renderedVideo` is the burned output when the task burned subtitles.
    public static func recorded(forFinishedFile fileURL: URL, renderedVideo: URL?) -> LibraryArtifactRole {
        let standardized = fileURL.standardizedFileURL
        switch standardized.pathExtension.lowercased() {
        case "mp4", "mov", "m4v", "mkv", "webm", "avi", "flv", "ts":
            return standardized == renderedVideo?.standardizedFileURL ? .renderedVideo : .video
        case "srt", "vtt", "ass":
            return TranslationLanguage.isTranslatedSubtitleFileName(standardized.lastPathComponent)
                ? .translatedSubtitle : .sourceSubtitle
        case "json" where SubtitleDocument.isSidecarFileName(standardized.lastPathComponent):
            return .subtitleDocument
        case "json" where ScreenTextDocument.isSidecarFileName(standardized.lastPathComponent):
            return .screenText
        default:
            return .other
        }
    }
}

public enum LibraryPathError: LocalizedError, Sendable, Equatable {
    case invalidRelativePath(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRelativePath(let path):
            return "Library artifacts must use a safe relative path: \(path)"
        }
    }
}

/// An output owned by a library version. Only a path relative to the managed
/// downloads directory is persisted; machine-specific absolute paths are not.
public struct LibraryArtifact: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let role: LibraryArtifactRole
    public let relativePath: String
    public let size: Int64?
    public let modifiedAt: Date?
    /// The stored role when this version does not know it; `role` is `.other`.
    fileprivate var unknownRole: String?

    public init(
        id: UUID = UUID(),
        role: LibraryArtifactRole,
        relativePath: String,
        size: Int64? = nil,
        modifiedAt: Date? = nil
    ) throws {
        let normalizedPath = relativePath.replacingOccurrences(of: "\\", with: "/")
        guard Self.isSafeRelativePath(normalizedPath) else {
            throw LibraryPathError.invalidRelativePath(relativePath)
        }

        self.id = id
        self.role = role
        self.relativePath = normalizedPath
        self.size = size
        self.modifiedAt = modifiedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let storedRole = try container.decodeTolerantEnum(LibraryArtifactRole.self, forKey: .role, fallback: .other)
        self = try Self(
            id: try container.decode(UUID.self, forKey: .id),
            role: storedRole.value,
            relativePath: try container.decode(String.self, forKey: .relativePath),
            size: try container.decodeIfPresent(Int64.self, forKey: .size),
            modifiedAt: try container.decodeIfPresent(Date.self, forKey: .modifiedAt)
        )
        unknownRole = storedRole.unknownRawValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(unknownRole ?? role.rawValue, forKey: .role)
        try container.encode(relativePath, forKey: .relativePath)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(modifiedAt, forKey: .modifiedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case role
        case relativePath
        case size
        case modifiedAt
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasPrefix("~"),
              !path.contains("://"),
              !path.contains("\u{0000}") else {
            return false
        }

        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            return false
        }

        // Reject a Windows drive prefix after normalising backslashes.
        guard path.range(of: "^[A-Za-z]:", options: .regularExpression) == nil else {
            return false
        }

        return true
    }
}

/// A file chosen to repair a missing artifact must remain inside the managed
/// downloads directory. This keeps the library portable and prevents a Finder
/// selection from turning a persistent record into an arbitrary absolute path.
public enum LibraryArtifactRelinkError: LocalizedError, Sendable, Equatable {
    case outsideManagedDirectory

    public var errorDescription: String? {
        switch self {
        case .outsideManagedDirectory:
            return "Choose a file inside the managed downloads folder."
        }
    }
}

public enum LibraryArtifactRelinker {
    /// Produces a replacement record without changing the artifact identity or
    /// role. The selected file must resolve underneath `managedRootURL`.
    public static func replacement(
        for original: LibraryArtifact,
        selectedURL: URL,
        managedRootURL: URL,
        size: Int64?,
        modifiedAt: Date?
    ) throws -> LibraryArtifact {
        guard let relativePath = managedRelativePath(
            for: selectedURL,
            within: managedRootURL
        ) else {
            throw LibraryArtifactRelinkError.outsideManagedDirectory
        }
        var replacement = try LibraryArtifact(
            id: original.id,
            role: original.role,
            relativePath: relativePath,
            size: size,
            modifiedAt: modifiedAt
        )
        replacement.unknownRole = original.unknownRole
        return replacement
    }

    /// Returns a safe relative path only when both paths resolve to the same
    /// managed hierarchy. Resolving symlinks closes the common `Downloads/foo`
    /// -> `/outside` escape before any value is persisted.
    public static func managedRelativePath(
        for selectedURL: URL,
        within managedRootURL: URL
    ) -> String? {
        let rootURL = managedRootURL.standardizedFileURL.resolvingSymlinksInPath()
        let selectedURL = selectedURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard selectedURL.path.hasPrefix(rootPath) else { return nil }
        let relativePath = String(selectedURL.path.dropFirst(rootPath.count))
        guard !relativePath.isEmpty else { return nil }
        return relativePath
    }
}

public enum LibraryItemState: String, Codable, Sendable, Equatable, CaseIterable {
    case queued
    case cancelling
    case downloading
    case transcribing
    case translating
    case transcoding
    case burning
    case completed
    case partialSuccess
    case needsAttention
    case interrupted
    case failed
    case cancelled

    /// A queued task has a mutable configuration and has not entered the
    /// processing pipeline yet. Keep it distinct from a paused/running task.
    public var isQueued: Bool {
        self == .queued
    }

    /// A run has started and its processing configuration is immutable until
    /// it reaches a terminal state. `cancelling` remains running until all
    /// child processes and slot pools have actually converged.
    public var isRunning: Bool {
        switch self {
        case .cancelling, .downloading, .transcribing, .translating, .transcoding, .burning:
            return true
        case .queued, .completed, .partialSuccess, .needsAttention, .interrupted, .failed, .cancelled:
            return false
        }
    }

    public var isActive: Bool { isQueued || isRunning }

    public var needsAttention: Bool {
        switch self {
        case .partialSuccess, .needsAttention, .interrupted, .failed:
            return true
        case .queued, .cancelling, .downloading, .transcribing, .translating, .transcoding, .burning, .completed, .cancelled:
            return false
        }
    }
}

public enum LibraryProcessingStage: String, Codable, Sendable, Equatable, CaseIterable {
    case download
    case transcribe
    case translate
    case transcode
    case burning
    case complete
    case recovery
}

/// The durable category of a user-visible processing issue. These values are
/// intentionally stable: the library stores an actionable reason, never a
/// raw transport error or a runtime diagnostic.
public enum ProcessingAttentionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case loginRequired
    case fileMissing
    case capabilityUnavailable
    case interrupted
    case processingFailed
    case needsReview

    fileprivate var defaultTitle: String {
        switch self {
        case .loginRequired: "需要登录"
        case .fileMissing: "找不到文件"
        case .capabilityUnavailable: "需要准备字幕识别"
        case .interrupted: "任务已中断"
        case .processingFailed: "处理失败"
        case .needsReview: "需要重新检查"
        }
    }

    fileprivate var defaultSummary: String {
        switch self {
        case .loginRequired: "请登录后重试。"
        case .fileMissing: "原文件已移动或不可用。"
        case .capabilityUnavailable: "字幕识别尚未准备好。"
        case .interrupted: "上次任务已中断。"
        case .processingFailed: "处理未完成，可重试。"
        case .needsReview: "需要重新检查此任务。"
        }
    }
}

/// A recovery action that is safe to persist and can later be rendered by a
/// workspace without parsing user-facing error text.
public enum ProcessingAttentionAction: String, Codable, Sendable, Equatable, CaseIterable {
    case login
    case locateFile
    case prepareLocalRecognition
    case configureCloudRecognition
    case restart
    case retry
    case review
}

/// A privacy-safe explanation for an item that needs user attention. It only
/// records a stable category, a fixed safe title, a scrubbed human-readable
/// summary, the next action, the affected stage, and a timestamp.
public struct ProcessingAttention: Codable, Sendable, Equatable {
    public let kind: ProcessingAttentionKind
    public let title: String
    public let summary: String
    public let primaryAction: ProcessingAttentionAction
    public let stage: LibraryProcessingStage
    public let occurredAt: Date
    /// The classified cause, when the code that failed knew it. Optional and additive:
    /// `kind`, `title` and `summary` are still written as before, so an older version
    /// reads the record as it always did and keeps this key when it writes. Never holds
    /// a detail line (see `Failure.persisted`). Read it through `currentFailure`.
    public private(set) var failure: Failure?
    /// Stored values this version does not know, written back unchanged.
    private var unknownKind: String?
    private var unknownPrimaryAction: String?
    private var unknownStage: String?

    public init(
        kind: ProcessingAttentionKind,
        summary: String? = nil,
        primaryAction: ProcessingAttentionAction,
        stage: LibraryProcessingStage,
        occurredAt: Date = Date(),
        failure: Failure? = nil
    ) {
        self.kind = kind
        self.title = kind.defaultTitle
        self.summary = Self.sanitizedSummary(from: summary) ?? kind.defaultSummary
        self.primaryAction = primaryAction
        self.stage = stage
        self.occurredAt = occurredAt
        // Stamped with this attention's time, so a failure an older version carried
        // over onto a newer attention (its merge keeps keys it does not know) no
        // longer matches and is ignored.
        self.failure = failure.map { failure in
            var bound = failure.persisted
            bound.occurredAt = occurredAt
            return bound
        }
    }

    /// The failure, only while it still belongs to this attention: written together
    /// with it (same time) and of a kind this version understands.
    public var currentFailure: Failure? {
        guard let failure, failure.kind.isRecognized, failure.occurredAt == occurredAt else { return nil }
        return failure
    }

    /// The category to show and act on. The stored `kind` wins whenever it is specific
    /// (sign-in, file missing, setup, interrupted): the text rules that chose it are what
    /// the library has always shown. Only a generic stored kind (failed, needs review) is
    /// refined by the classified failure. Records without one read as they always did.
    public var resolvedKind: ProcessingAttentionKind {
        guard kind == .processingFailed || kind == .needsReview, let failure = currentFailure else { return kind }
        return failure.kind.processingAttentionKind
    }

    /// The action that goes with `resolvedKind`: the stored one while the two kinds
    /// agree, else the action that category always gets.
    public var resolvedPrimaryAction: ProcessingAttentionAction {
        let resolved = resolvedKind
        guard resolved != kind else { return primaryAction }
        switch resolved {
        case .loginRequired: return .login
        case .fileMissing: return .locateFile
        case .capabilityUnavailable:
            return currentFailure?.recognitionEngine == .cloud ? .configureCloudRecognition : .prepareLocalRecognition
        case .interrupted: return .restart
        case .processingFailed: return .retry
        case .needsReview: return .review
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case title
        case summary
        case primaryAction
        case stage
        case occurredAt
        case failure
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let storedKind = try container.decodeTolerantEnum(
            ProcessingAttentionKind.self, forKey: .kind, fallback: .needsReview
        )
        let storedAction = try container.decodeTolerantEnum(
            ProcessingAttentionAction.self, forKey: .primaryAction, fallback: .review
        )
        let storedStage = try container.decodeTolerantEnum(
            LibraryProcessingStage.self, forKey: .stage, fallback: .recovery
        )
        self.init(
            kind: storedKind.value,
            summary: try container.decodeIfPresent(String.self, forKey: .summary),
            primaryAction: storedAction.value,
            stage: storedStage.value,
            // A fixed date, not "now": reading the same file twice must give
            // the same record, or the store would see a change nobody made.
            occurredAt: try container.decodeIfPresent(Date.self, forKey: .occurredAt)
                ?? Date(timeIntervalSince1970: 0)
        )
        // Read as stored, not re-stamped: a failure whose time differs from the
        // attention's was carried over by an older writer and must stay recognisable.
        // A value this version cannot read is ignored here; the library merge keeps it on disk.
        failure = ((try? container.decodeIfPresent(Failure.self, forKey: .failure)) ?? nil)?.persisted
        unknownKind = storedKind.unknownRawValue
        unknownPrimaryAction = storedAction.unknownRawValue
        unknownStage = storedStage.unknownRawValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(unknownKind ?? kind.rawValue, forKey: .kind)
        try container.encode(title, forKey: .title)
        try container.encode(summary, forKey: .summary)
        try container.encode(unknownPrimaryAction ?? primaryAction.rawValue, forKey: .primaryAction)
        try container.encode(unknownStage ?? stage.rawValue, forKey: .stage)
        try container.encode(occurredAt, forKey: .occurredAt)
        try container.encodeIfPresent(failure, forKey: .failure)
    }

    /// Runtime status strings are untrusted. The library persists only copy
    /// generated by this type, plus a narrowly validated login-site sentence;
    /// arbitrary process output can contain headers, credentials, or paths.
    static func sanitizedSummary(from rawStatus: String?) -> String? {
        guard let rawStatus else { return nil }
        let normalized = rawStatus.trimmingCharacters(in: .whitespacesAndNewlines)
        let ownedCopy = Set(ProcessingAttentionKind.allCases.map(\.defaultSummary)).union([
            "本地字幕识别尚未准备好。",
            "云端字幕识别尚未准备好。",
        ])
        if ownedCopy.contains(normalized) {
            return normalized
        }

        guard normalized.range(
            of: #"^请登录 [A-Za-z0-9.-]{1,253} 后重试。$"#,
            options: .regularExpression
        ) != nil else {
            return nil
        }
        return normalized
    }
}

/// What the app checked for itself about a task that stopped, instead of reading
/// its status sentence: whether the video it kept is still there, and whether the
/// recognition it still needed can run.
public struct ProcessingStopFacts: Sendable, Equatable {
    /// The task kept a video and none is on disk any more.
    public var videoIsMissing: Bool
    /// The recognition the task still needed, when it cannot run with the task's settings.
    public var unavailableRecognition: RecognitionEngineKind?

    public init(videoIsMissing: Bool = false, unavailableRecognition: RecognitionEngineKind? = nil) {
        self.videoIsMissing = videoIsMissing
        self.unavailableRecognition = unavailableRecognition
    }

    /// The cause these facts amount to, or nil for a plain failure.
    public var cause: Failure? {
        if videoIsMissing { return Failure(kind: .fileMissing) }
        if let unavailableRecognition {
            return Failure(kind: .recognitionUnavailable, recognitionEngine: unavailableRecognition)
        }
        return nil
    }
}

/// Converts runtime-only queue state into a durable, privacy-safe recovery
/// record. The classifier deliberately accepts primitive facts so it can be
/// tested without serialising a QueueItem or AppSettings snapshot.
public enum ProcessingAttentionClassifier {
    public static func classify(
        state: LibraryItemState,
        stage: LibraryProcessingStage,
        statusText: String?,
        loginSite: String?,
        usesLocalRecognition: Bool,
        usesCloudRecognition: Bool,
        occurredAt: Date,
        failure: Failure? = nil,
        facts: ProcessingStopFacts? = nil
    ) -> ProcessingAttention? {
        // Only a failed task carries a cause from the code that failed; one this
        // version does not know says nothing.
        let classified = state == .failed ? failure.flatMap { $0.kind.isRecognized ? $0 : nil } : nil
        // What the app checked for itself applies to a partial result as well.
        let checked = state == .failed || state == .partialSuccess ? facts?.cause : nil
        let cause = classified ?? checked
        guard let attention = classifyByFacts(
            state: state,
            stage: stage,
            statusText: statusText,
            loginSite: loginSite,
            usesLocalRecognition: usesLocalRecognition,
            usesCloudRecognition: usesCloudRecognition,
            occurredAt: occurredAt,
            cause: cause,
            readsSentence: facts == nil
        ) else { return nil }
        // The cause rides along for readers that understand it: the one the failing code
        // classified (only failures carry one), else the one the app checked.
        let carried: Failure?
        if let failure, state == .failed || state == .needsAttention {
            carried = failure
        } else {
            carried = classified == nil ? checked : nil
        }
        guard let failure = carried else { return attention }
        return ProcessingAttention(
            kind: attention.kind,
            summary: attention.summary,
            primaryAction: attention.primaryAction,
            stage: attention.stage,
            occurredAt: attention.occurredAt,
            failure: failure
        )
    }

    private static func classifyByFacts(
        state: LibraryItemState,
        stage: LibraryProcessingStage,
        statusText: String?,
        loginSite: String?,
        usesLocalRecognition: Bool,
        usesCloudRecognition: Bool,
        occurredAt: Date,
        cause: Failure?,
        readsSentence: Bool
    ) -> ProcessingAttention? {
        if let loginSite {
            return ProcessingAttention(
                kind: .loginRequired,
                summary: loginSummary(for: loginSite),
                primaryAction: .login,
                stage: stage,
                occurredAt: occurredAt
            )
        }

        switch state {
        case .interrupted:
            return ProcessingAttention(
                kind: .interrupted,
                primaryAction: .restart,
                stage: stage,
                occurredAt: occurredAt
            )
        case .queued:
            // A queued draft remains editable even when its eventual local or
            // cloud capability is not ready. Surface setup only if the person
            // starts it, rather than turning a draft into a failure state.
            return nil
        case .failed, .partialSuccess:
            // A cause the failing code classified decides, and the sentence is not read:
            // a download error that happens to mention a file or a setting is neither a
            // missing file nor recognition that needs setting up.
            if let cause {
                return classifyByCause(
                    cause,
                    stage: stage,
                    usesLocalRecognition: usesLocalRecognition,
                    usesCloudRecognition: usesCloudRecognition,
                    occurredAt: occurredAt
                )
            }
            // The caller checked the facts and found neither: a plain failure. Its
            // sentence is not read, so rewording it cannot change what is stored.
            guard readsSentence else {
                return ProcessingAttention(
                    kind: .processingFailed,
                    primaryAction: .retry,
                    stage: stage,
                    occurredAt: occurredAt
                )
            }
            // No cause and no checked facts: a status written by an older version. The
            // sentence is all there is to go by, so these words must keep matching.
            if isFileMissingStatus(statusText) {
                return ProcessingAttention(
                    kind: .fileMissing,
                    primaryAction: .locateFile,
                    stage: stage,
                    occurredAt: occurredAt
                )
            }
            if usesLocalRecognition, isCapabilitySetupStatus(statusText) {
                return ProcessingAttention(
                    kind: .capabilityUnavailable,
                    summary: "本地字幕识别尚未准备好。",
                    primaryAction: .prepareLocalRecognition,
                    stage: stage,
                    occurredAt: occurredAt
                )
            }
            if usesCloudRecognition, isCapabilitySetupStatus(statusText) {
                return ProcessingAttention(
                    kind: .capabilityUnavailable,
                    summary: "云端字幕识别尚未准备好。",
                    primaryAction: .configureCloudRecognition,
                    stage: stage,
                    occurredAt: occurredAt
                )
            }
            return ProcessingAttention(
                kind: .processingFailed,
                primaryAction: .retry,
                stage: stage,
                occurredAt: occurredAt
            )
        case .needsAttention:
            return ProcessingAttention(
                kind: .needsReview,
                primaryAction: .review,
                stage: stage,
                occurredAt: occurredAt
            )
        case .cancelling, .downloading, .transcribing, .translating, .transcoding, .burning, .completed, .cancelled:
            return nil
        }
    }

    private static func classifyByCause(
        _ cause: Failure,
        stage: LibraryProcessingStage,
        usesLocalRecognition: Bool,
        usesCloudRecognition: Bool,
        occurredAt: Date
    ) -> ProcessingAttention {
        switch cause.kind {
        case .fileMissing:
            return ProcessingAttention(
                kind: .fileMissing,
                primaryAction: .locateFile,
                stage: stage,
                occurredAt: occurredAt
            )
        case .recognitionUnavailable:
            // The failure names the engine; without one, the task's own choice does.
            let isCloud: Bool
            switch cause.recognitionEngine {
            case .cloud?: isCloud = true
            case .local?: isCloud = false
            case .unrecognized?, nil: isCloud = usesCloudRecognition && !usesLocalRecognition
            }
            return ProcessingAttention(
                kind: .capabilityUnavailable,
                summary: isCloud ? "云端字幕识别尚未准备好。" : "本地字幕识别尚未准备好。",
                primaryAction: isCloud ? .configureCloudRecognition : .prepareLocalRecognition,
                stage: stage,
                occurredAt: occurredAt
            )
        default:
            // Every other cause is stored as a plain failure; `resolvedKind` refines it
            // from the failure that rides along.
            return ProcessingAttention(
                kind: .processingFailed,
                primaryAction: .retry,
                stage: stage,
                occurredAt: occurredAt
            )
        }
    }

    private static func loginSummary(for rawSite: String) -> String {
        guard let site = safeSiteLabel(rawSite) else { return "请登录后重试。" }
        return "请登录 \(site) 后重试。"
    }

    private static func safeSiteLabel(_ rawSite: String) -> String? {
        let trimmed = rawSite.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 253,
              trimmed.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil,
              !trimmed.contains("..") else {
            return nil
        }
        let withoutWWW = trimmed.lowercased().hasPrefix("www.") ? String(trimmed.dropFirst(4)) : trimmed
        return withoutWWW
    }

    private static func isCapabilitySetupStatus(_ statusText: String?) -> Bool {
        guard let statusText else { return false }
        let lowered = statusText.lowercased()
        let markers = [
            "not ready", "needs setup", "setup required", "not configured", "configure",
            "尚未准备", "尚未準備", "未准备", "未準備", "未配置", "未設定", "需要设置", "需要設定", "配置", "設定"
        ]
        return markers.contains(where: lowered.contains)
    }

    private static func isFileMissingStatus(_ statusText: String?) -> Bool {
        guard let statusText else { return false }
        let lowered = statusText.lowercased()
        let markers = [
            "file not found", "missing file", "file moved", "no such file",
            "文件已移动", "文件已移動", "文件缺失", "文件不存在", "找不到文件"
        ]
        return markers.contains(where: lowered.contains)
    }
}

public struct LibraryActualModels: Codable, Sendable, Equatable {
    public var transcription: String?
    public var translation: String?

    public init(transcription: String? = nil, translation: String? = nil) {
        self.transcription = transcription
        self.translation = translation
    }
}

/// A deliberately narrow processing snapshot. It is enough to explain a
/// result and create a later reprocess request, but has no account settings,
/// tokens, cookies, or API credentials.
public struct LibraryProcessingConfiguration: Codable, Sendable, Equatable {
    public var outputFormat: String?
    public var subtitleMode: String?
    public var subtitleSource: String?
    public var transcriptionModel: String?
    public var translationModel: String?
    public var targetLanguage: String?
    public var subtitleStyle: String?
    public var quality: String?
    /// Where the translation came from when it was not a translation service:
    /// `PlatformTargetSubtitle.librarySourceValue` for the video's own subtitle. nil (and
    /// left out of the file) for every AI translation, so older files are unchanged.
    public var translationSource: String?
    /// Public lyrics and this version's translation: `"lrclib:<id>"` records the lyrics
    /// it was checked against (a record only: a reprocess looks them up again only when
    /// the setting is on). `"off"` is a request: this version was translated without
    /// lyrics on purpose, and a reprocess of it does the same. nil (left out of the
    /// file) otherwise, so older files are unchanged.
    public var lyricsReference: String?

    /// The `lyricsReference` value of a version translated without lyrics on purpose.
    public static let lyricsReferenceOff = "off"

    public init(
        outputFormat: String? = nil,
        subtitleMode: String? = nil,
        subtitleSource: String? = nil,
        transcriptionModel: String? = nil,
        translationModel: String? = nil,
        targetLanguage: String? = nil,
        subtitleStyle: String? = nil,
        quality: String? = nil,
        translationSource: String? = nil,
        lyricsReference: String? = nil
    ) {
        self.outputFormat = outputFormat
        self.subtitleMode = subtitleMode
        self.subtitleSource = subtitleSource
        self.transcriptionModel = transcriptionModel
        self.translationModel = translationModel
        self.targetLanguage = targetLanguage
        self.subtitleStyle = subtitleStyle
        self.quality = quality
        self.translationSource = translationSource
        self.lyricsReference = lyricsReference
    }

    /// The version was checked against public lyrics (`"lrclib:<id>"`).
    public var usedLyricsReference: Bool {
        guard let lyricsReference else { return false }
        return lyricsReference.hasPrefix("lrclib:")
    }

    /// The version asked to be translated without lyrics.
    public var declinesLyricsReference: Bool { lyricsReference == Self.lyricsReferenceOff }

    /// The translation is the video's own subtitle, not a translation service's.
    public var usesPlatformTranslation: Bool {
        translationSource == PlatformTargetSubtitle.librarySourceValue
    }
}

public struct ProcessingSummary: Codable, Sendable, Equatable {
    public var state: LibraryItemState {
        didSet { unknownState = nil }
    }
    public var stage: LibraryProcessingStage {
        didSet { unknownStage = nil }
    }
    public var progress: Double
    public var actualModels: LibraryActualModels
    public var configuration: LibraryProcessingConfiguration
    public var attention: ProcessingAttention?
    public var updatedAt: Date
    /// Stored values this version does not know. They are written back until
    /// the app assigns the property, even when it assigns the fallback value.
    private var unknownState: String?
    private var unknownStage: String?

    public init(
        state: LibraryItemState,
        stage: LibraryProcessingStage,
        progress: Double,
        actualModels: LibraryActualModels = .init(),
        configuration: LibraryProcessingConfiguration = .init(),
        attention: ProcessingAttention? = nil,
        updatedAt: Date = Date()
    ) {
        self.state = state
        self.stage = stage
        self.progress = min(max(progress, 0), 1)
        self.actualModels = actualModels
        self.configuration = configuration
        self.attention = attention
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case state
        case stage
        case progress
        case actualModels
        case configuration
        case attention
        case updatedAt
    }

    /// An unknown state reads as "needs attention": it is neither running nor
    /// claimed to be finished.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let storedState = try container.decodeTolerantEnum(
            LibraryItemState.self, forKey: .state, fallback: .needsAttention
        )
        let storedStage = try container.decodeTolerantEnum(
            LibraryProcessingStage.self, forKey: .stage, fallback: .recovery
        )
        state = storedState.value
        stage = storedStage.value
        progress = try container.decodeIfPresent(Double.self, forKey: .progress) ?? 0
        actualModels = try container.decodeIfPresent(LibraryActualModels.self, forKey: .actualModels) ?? .init()
        configuration = try container.decodeIfPresent(
            LibraryProcessingConfiguration.self, forKey: .configuration
        ) ?? .init()
        attention = try container.decodeIfPresent(ProcessingAttention.self, forKey: .attention)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        unknownState = storedState.unknownRawValue
        unknownStage = storedStage.unknownRawValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(unknownState ?? state.rawValue, forKey: .state)
        try container.encode(unknownStage ?? stage.rawValue, forKey: .stage)
        try container.encode(progress, forKey: .progress)
        try container.encode(actualModels, forKey: .actualModels)
        try container.encode(configuration, forKey: .configuration)
        try container.encodeIfPresent(attention, forKey: .attention)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

public struct LibraryVersion: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var number: Int
    public var processing: ProcessingSummary
    public var artifacts: [LibraryArtifact]
    public let createdAt: Date
    /// The last time the person corrected (or restored) this version's
    /// subtitles; nil when they are as produced. A burned video older than
    /// this lacks the corrections. Optional and omitted when nil, so the
    /// record reads the same in builds before M3c (which ignore it).
    public var subtitlesRevisedAt: Date?
    /// The last time this version's subtitle times were put back on the
    /// video's clock (`LocalASRSubtitleClockRepair`). Unlike a correction it
    /// cannot be undone, so a burned video older than this keeps lacking it
    /// when every correction is restored. Optional and omitted when nil.
    public var subtitlesRetimedAt: Date?
    /// The folder this version's artifact paths are relative to, when it is
    /// not the default downloads folder (M5: a chosen download folder). Nil:
    /// the default folder, as for every record written before M5. Optional
    /// and omitted when nil, so such records read the same everywhere.
    public var rootPath: String?
    /// True when a 2K/4K "Automatic" download could not be converted to H.265
    /// for playback and this version kept the original file (a codec this Mac
    /// may not play). The in-memory queue note is gone after a restart; this
    /// keeps it. Only `true` or nil: nil is omitted from the file, so records
    /// read the same in builds that predate it (which ignore the key).
    public var playbackConversionKeptOriginal: Bool?

    public init(
        id: UUID = UUID(),
        number: Int,
        processing: ProcessingSummary,
        artifacts: [LibraryArtifact] = [],
        createdAt: Date = Date(),
        subtitlesRevisedAt: Date? = nil,
        rootPath: String? = nil,
        playbackConversionKeptOriginal: Bool? = nil,
        subtitlesRetimedAt: Date? = nil
    ) {
        self.id = id
        self.number = number
        self.processing = processing
        self.artifacts = artifacts
        self.createdAt = createdAt
        self.subtitlesRevisedAt = subtitlesRevisedAt
        self.rootPath = Self.normalizedRootPath(rootPath)
        self.playbackConversionKeptOriginal = playbackConversionKeptOriginal == true ? true : nil
        self.subtitlesRetimedAt = subtitlesRetimedAt
    }

    /// The folder to resolve this version's artifacts in.
    public func root(default defaultRoot: URL) -> URL {
        guard let rootPath else { return defaultRoot }
        return URL(fileURLWithPath: rootPath, isDirectory: true)
    }

    /// The value to store for files under `root`: nil for the default folder.
    public static func storedRootPath(for root: URL, defaultRoot: URL) -> String? {
        let path = root.standardizedFileURL.path
        guard path != defaultRoot.standardizedFileURL.path else { return nil }
        return normalizedRootPath(path)
    }

    static func normalizedRootPath(_ value: String?) -> String? {
        guard let value, value.hasPrefix("/") else { return nil }
        let path = URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL.path
        return path == "/" ? nil : path
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        number = try container.decode(Int.self, forKey: .number)
        processing = try container.decode(ProcessingSummary.self, forKey: .processing)
        artifacts = try container.decodeReadableElements(LibraryArtifact.self, forKey: .artifacts)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? processing.updatedAt
        subtitlesRevisedAt = try? container.decodeIfPresent(Date.self, forKey: .subtitlesRevisedAt)
        subtitlesRetimedAt = try? container.decodeIfPresent(Date.self, forKey: .subtitlesRetimedAt)
        rootPath = Self.normalizedRootPath((try? container.decodeIfPresent(String.self, forKey: .rootPath)) ?? nil)
        let keptOriginal = (try? container.decodeIfPresent(Bool.self, forKey: .playbackConversionKeptOriginal)) ?? nil
        playbackConversionKeptOriginal = keptOriginal == true ? true : nil
    }
}

public struct LibraryItem: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var title: String
    public var source: LibrarySourceDescriptor?
    /// An explicit bookmark, never inferred from a missing local artifact.
    public var onlinePlayback: Bool?
    /// Sanitized remote thumbnail descriptor. It is optional so a recovered
    /// local file can still be represented without inventing a preview URL.
    public var thumbnail: LibrarySourceDescriptor?
    public var tags: [String]
    public var isPinned: Bool
    public var note: String?
    public var versions: [LibraryVersion]
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        source: LibrarySourceDescriptor? = nil,
        thumbnail: LibrarySourceDescriptor? = nil,
        tags: [String] = [],
        isPinned: Bool = false,
        note: String? = nil,
        versions: [LibraryVersion] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.source = source
        self.thumbnail = thumbnail
        self.tags = tags
        self.isPinned = isPinned
        self.note = note
        self.versions = versions
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var latestVersion: LibraryVersion? {
        versions.max { lhs, rhs in
            lhs.number == rhs.number ? lhs.createdAt < rhs.createdAt : lhs.number < rhs.number
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case source
        case onlinePlayback
        case thumbnail
        case tags
        case isPinned
        case note
        case versions
        case createdAt
        case updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let versions = try container.decodeReadableElements(LibraryVersion.self, forKey: .versions)
        // Missing dates come from the record itself, never from the clock, so
        // reading the same file twice always gives the same record.
        let storedCreatedAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        let storedUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
        let createdAt = storedCreatedAt
            ?? storedUpdatedAt
            ?? versions.map(\.createdAt).min()
            ?? Date(timeIntervalSince1970: 0)
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            title: try container.decode(String.self, forKey: .title),
            // A source or thumbnail in a form this version cannot read must
            // not hide the video. The store keeps the stored value.
            source: try? container.decodeIfPresent(LibrarySourceDescriptor.self, forKey: .source),
            thumbnail: try? container.decodeIfPresent(LibrarySourceDescriptor.self, forKey: .thumbnail),
            tags: try container.decodeIfPresent([String].self, forKey: .tags) ?? [],
            isPinned: try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false,
            note: try container.decodeIfPresent(String.self, forKey: .note),
            versions: versions,
            createdAt: createdAt,
            updatedAt: storedUpdatedAt ?? createdAt
        )
        onlinePlayback = try container.decodeIfPresent(Bool.self, forKey: .onlinePlayback)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encodeIfPresent(onlinePlayback, forKey: .onlinePlayback)
        try container.encodeIfPresent(thumbnail, forKey: .thumbnail)
        try container.encode(tags, forKey: .tags)
        try container.encode(isPinned, forKey: .isPinned)
        try container.encodeIfPresent(note, forKey: .note)
        try container.encode(versions, forKey: .versions)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

public struct LibraryTag: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String

    /// Tag identity ignores case, while preserving differences in accents.
    public static func isSameName(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: .caseInsensitive) == .orderedSame
    }

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct LibraryEnvelope: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 4

    public var schemaVersion: Int
    public var tags: [LibraryTag]
    public var items: [LibraryItem]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        tags: [LibraryTag] = [],
        items: [LibraryItem] = []
    ) {
        self.schemaVersion = schemaVersion
        self.tags = tags
        self.items = items
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case tags
        case items
    }

    /// A version-less file is the v0 library shape. The store owns advancing it
    /// to `currentSchemaVersion` after decoding so migration remains explicit.
    /// Records this version cannot read are left out here and kept in the file
    /// by the store.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        tags = try container.decodeReadableElements(LibraryTag.self, forKey: .tags)
        items = try container.decodeReadableElements(LibraryItem.self, forKey: .items)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(tags, forKey: .tags)
        try container.encode(items, forKey: .items)
    }
}
