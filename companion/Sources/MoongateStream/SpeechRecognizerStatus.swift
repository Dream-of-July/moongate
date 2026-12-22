import Foundation

/// The availability of a recognizer, independent of which one the person selected.
public enum SpeechRecognizerStatus: Equatable, Sendable {
    case checking, unknown, unavailable, unsupportedLanguage, needsDownload, downloading, ready, failed

    public var text: String {
        switch self {
        case .checking: "检查中"
        case .unknown: "状态未确认"
        case .unavailable: "不可用"
        case .unsupportedLanguage: "仅支持英语"
        case .needsDownload: "未下载"
        case .downloading: "下载中"
        case .ready: "可用"
        case .failed: "下载失败"
        }
    }

    public var systemTitle: String { self == .unavailable ? "系统不可用" : "系统识别" }
    public var systemAlternative: String? { self == .unavailable ? "可手动切换到 Whisper" : nil }

    public static func system(observed: Self, installing: Bool, failed: Bool) -> Self {
        if observed == .unavailable || observed == .checking || observed == .unknown { return observed }
        if installing || observed == .downloading { return .downloading }
        if failed && observed == .needsDownload { return .failed }
        return observed
    }

    public static func whisper(installed: Bool, downloading: Bool, failed: Bool, supportsLanguage: Bool) -> Self {
        if !supportsLanguage { return .unsupportedLanguage }
        if downloading { return .downloading }
        if installed { return .ready }
        return failed ? .failed : .needsDownload
    }
}

/// Binds read-only results to one selected language and one particular probe.
/// The same language can be selected again after another language or a refresh.
public struct SpeechSystemProbe: Sendable {
    public struct TaskKey: Equatable, Sendable {
        public let language: String
        public let installing: Bool
        fileprivate let selectionRevision: UInt64
    }

    public struct Ticket: Equatable, Sendable {
        public let language: String
        fileprivate let id: UUID
    }

    private var language: String?
    private var selectionRevision: UInt64 = 0
    private var active: Ticket?
    private var status: SpeechRecognizerStatus = .checking
    private var failed = false

    public init() {}

    public func taskKey(language: String, installing: Bool) -> TaskKey {
        .init(language: language, installing: installing, selectionRevision: selectionRevision)
    }

    public mutating func select(_ language: String) {
        guard self.language != language else { return }
        // SwiftUI may reconcile after A → B → A, when the final language alone is unchanged.
        selectionRevision &+= 1
        reset(to: language)
    }

    private mutating func reset(to language: String) {
        self.language = language
        active = nil
        status = .checking
        failed = false
    }

    public mutating func begin(_ language: String) -> Ticket {
        // Starting or finishing a probe must never invalidate its own view task.
        if self.language != language { reset(to: language) }
        let ticket = Ticket(language: language, id: UUID())
        active = ticket
        status = .checking
        return ticket
    }

    public func owns(_ ticket: Ticket) -> Bool { active == ticket }

    public mutating func record(_ status: SpeechRecognizerStatus, from ticket: Ticket) {
        guard owns(ticket) else { return }
        update(status)
    }

    public mutating func willInstall(for language: String) {
        guard self.language == language else { return }
        active = nil
        failed = false
    }

    /// The caller still owns the separate, user-tapped install operation.
    public mutating func recordInstallation(_ status: SpeechRecognizerStatus, failed: Bool, for language: String) {
        guard self.language == language else { return }
        active = nil
        self.failed = failed
        update(status)
    }

    public func readiness(for language: String, installing: Bool = false) -> SpeechRecognizerStatus {
        guard self.language == language else { return .checking }
        return .system(observed: status, installing: installing, failed: failed)
    }

    private mutating func update(_ status: SpeechRecognizerStatus) {
        self.status = status
        if status == .ready { failed = false }
    }
}
