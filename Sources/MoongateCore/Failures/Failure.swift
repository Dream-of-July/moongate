import Foundation
import MoongateMobileCore

/// A string-backed enum that keeps raw values it does not know. Decoding never
/// fails on an unknown value, and encoding writes it back unchanged, so a record
/// written by a newer version survives a round trip through this one.
public protocol PreservingRawEnum: RawRepresentable, Codable, Hashable, Sendable where RawValue == String {
    /// Every case except the one that carries an unknown raw value.
    static var knownCases: [Self] { get }
    static func unrecognized(_ rawValue: String) -> Self
    /// The stored raw value when this version did not recognise it.
    var unrecognizedRawValue: String? { get }
}

extension PreservingRawEnum {
    public init(rawValue: String) {
        self = Self.resolving(rawValue)
    }

    static func resolving(_ rawValue: String) -> Self {
        knownCases.first(where: { $0.rawValue == rawValue }) ?? .unrecognized(rawValue)
    }

    public var isRecognized: Bool { unrecognizedRawValue == nil }

    public init(from decoder: Decoder) throws {
        self = Self.resolving(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The one classification of why an item or a link failed. It is decided once,
/// where the cause is known (the tool boundary or the throw site), and every
/// screen derives its sentence and its recovery action from it.
public enum FailureKind: PreservingRawEnum {
    /// The site wants a signed-in or verified session. Payload: site, login URL, variant.
    case loginRequired
    /// Risk control (HTTP 412) or a site that returned no formats without another signal.
    case rateLimited
    /// A 403 that signing in does not fix (hotlink protection, region).
    case accessDenied
    case network
    case diskFull
    case folderNotWritable
    /// Payload: which component.
    case componentMissing
    /// yt-dlp (and possibly deno) too old for the site.
    case componentOutdated
    case drmProtected
    case unsupported
    case fileMissing
    /// Payload: local or cloud recognition.
    case recognitionUnavailable
    case translationUnavailable
    case interrupted
    /// Payload: the sanitized detail.
    case other
    case unrecognized(String)

    public static let knownCases: [FailureKind] = [
        .loginRequired, .rateLimited, .accessDenied, .network, .diskFull, .folderNotWritable,
        .componentMissing, .componentOutdated, .drmProtected, .unsupported, .fileMissing,
        .recognitionUnavailable, .translationUnavailable, .interrupted, .other,
    ]

    public var rawValue: String {
        switch self {
        case .loginRequired: "loginRequired"
        case .rateLimited: "rateLimited"
        case .accessDenied: "accessDenied"
        case .network: "network"
        case .diskFull: "diskFull"
        case .folderNotWritable: "folderNotWritable"
        case .componentMissing: "componentMissing"
        case .componentOutdated: "componentOutdated"
        case .drmProtected: "drmProtected"
        case .unsupported: "unsupported"
        case .fileMissing: "fileMissing"
        case .recognitionUnavailable: "recognitionUnavailable"
        case .translationUnavailable: "translationUnavailable"
        case .interrupted: "interrupted"
        case .other: "other"
        case .unrecognized(let raw): raw
        }
    }

    public var unrecognizedRawValue: String? {
        if case .unrecognized(let raw) = self { return raw }
        return nil
    }

    /// The kind the new-download flow and the item list use today.
    /// Kinds that flow does not distinguish fall back to `.other` (retry).
    public var linkFailureKind: LinkFailureKind {
        switch self {
        case .loginRequired: .loginRequired
        case .componentMissing: .componentMissing
        case .componentOutdated: .componentOutdated
        case .network: .network
        case .drmProtected, .unsupported: .unsupported
        case .rateLimited, .accessDenied, .diskFull, .folderNotWritable, .fileMissing,
             .recognitionUnavailable, .translationUnavailable, .interrupted, .other, .unrecognized:
            .other
        }
    }

    /// The durable category the library stores. Unknown kinds map to
    /// `.needsReview`, the same fallback an older reader uses.
    public var processingAttentionKind: ProcessingAttentionKind {
        switch self {
        case .loginRequired: .loginRequired
        case .fileMissing: .fileMissing
        case .recognitionUnavailable: .capabilityUnavailable
        case .interrupted: .interrupted
        case .rateLimited, .accessDenied, .network, .diskFull, .folderNotWritable, .componentMissing,
             .componentOutdated, .drmProtected, .unsupported, .translationUnavailable, .other:
            .processingFailed
        case .unrecognized: .needsReview
        }
    }
}

/// Where in the pipeline the failure happened.
public enum FailureStage: PreservingRawEnum {
    case sniff
    case analyze
    case download
    case prepareComponents
    case transcribe
    case translate
    case transcode
    case burn
    case unrecognized(String)

    public static let knownCases: [FailureStage] = [
        .sniff, .analyze, .download, .prepareComponents, .transcribe, .translate, .transcode, .burn,
    ]

    public var rawValue: String {
        switch self {
        case .sniff: "sniff"
        case .analyze: "analyze"
        case .download: "download"
        case .prepareComponents: "prepareComponents"
        case .transcribe: "transcribe"
        case .translate: "translate"
        case .transcode: "transcode"
        case .burn: "burn"
        case .unrecognized(let raw): raw
        }
    }

    public var unrecognizedRawValue: String? {
        if case .unrecognized(let raw) = self { return raw }
        return nil
    }
}

/// Why a sign-in is needed.
public enum LoginVariant: PreservingRawEnum {
    /// Never signed in, or the site asks for a browser verification.
    case signIn
    /// A saved sign-in exists but the site no longer accepts it.
    case expired
    /// Signed in or not, the content needs a paying or member account.
    case membersOnly
    case unrecognized(String)

    public static let knownCases: [LoginVariant] = [.signIn, .expired, .membersOnly]

    public var rawValue: String {
        switch self {
        case .signIn: "signIn"
        case .expired: "expired"
        case .membersOnly: "membersOnly"
        case .unrecognized(let raw): raw
        }
    }

    public var unrecognizedRawValue: String? {
        if case .unrecognized(let raw) = self { return raw }
        return nil
    }
}

/// The component a `componentMissing` failure is about.
public enum FailureComponent: PreservingRawEnum {
    case ytDlp
    case deno
    case ffmpeg
    case subtitleRenderer
    /// Component preparation as a whole (download or install of the bundle).
    case preparation
    case unrecognized(String)

    public static let knownCases: [FailureComponent] = [.ytDlp, .deno, .ffmpeg, .subtitleRenderer, .preparation]

    public var rawValue: String {
        switch self {
        case .ytDlp: "ytDlp"
        case .deno: "deno"
        case .ffmpeg: "ffmpeg"
        case .subtitleRenderer: "subtitleRenderer"
        case .preparation: "preparation"
        case .unrecognized(let raw): raw
        }
    }

    public var unrecognizedRawValue: String? {
        if case .unrecognized(let raw) = self { return raw }
        return nil
    }
}

/// Which recognition a `recognitionUnavailable` failure is about.
public enum RecognitionEngineKind: PreservingRawEnum {
    case local
    case cloud
    case unrecognized(String)

    public static let knownCases: [RecognitionEngineKind] = [.local, .cloud]

    public var rawValue: String {
        switch self {
        case .local: "local"
        case .cloud: "cloud"
        case .unrecognized(let raw): raw
        }
    }

    public var unrecognizedRawValue: String? {
        if case .unrecognized(let raw) = self { return raw }
        return nil
    }
}

/// One classified failure. Safe to keep: `detail` is redacted and shortened
/// when the value is made, and no other field holds tool output.
public struct Failure: Codable, Hashable, Sendable {
    public var kind: FailureKind
    public var stage: FailureStage?
    /// The login site (`youtube.com`, `bilibili.com`, or the page host) for `loginRequired`.
    public var site: String?
    /// The page to open for signing in, when known.
    public var loginURL: String?
    public var loginVariant: LoginVariant?
    public var component: FailureComponent?
    public var recognitionEngine: RecognitionEngineKind?
    /// One sanitized line for `other` and for diagnostics. Never raw stderr.
    public var detail: String?
    public var occurredAt: Date

    public init(
        kind: FailureKind,
        stage: FailureStage? = nil,
        site: String? = nil,
        loginURL: String? = nil,
        loginVariant: LoginVariant? = nil,
        component: FailureComponent? = nil,
        recognitionEngine: RecognitionEngineKind? = nil,
        detail: String? = nil,
        occurredAt: Date = Date()
    ) {
        self.kind = kind
        self.stage = stage
        self.site = site
        self.loginURL = loginURL.map(Self.sanitizedLoginURL)
        self.loginVariant = loginVariant
        self.component = component
        self.recognitionEngine = recognitionEngine
        self.detail = Self.sanitizedDetail(detail)
        self.occurredAt = occurredAt
    }

    /// What the library keeps: everything but the tool's detail line. The library stores
    /// an actionable cause, never transport output, even redacted.
    public var persisted: Failure {
        var copy = self
        copy.detail = nil
        return copy
    }

    /// The cause without its time, for telling whether two failures differ.
    public var cause: Failure {
        var copy = persisted
        copy.occurredAt = Date(timeIntervalSince1970: 0)
        return copy
    }

    /// Multi-line redaction first, then the public one-line display rule.
    static func sanitizedDetail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let line = LinkFailureClassifier.sanitizedReason(DiagnosticRedactor().redact(raw))
        return line.isEmpty ? nil : line
    }

    /// A login page keeps scheme, host and path; a query may carry a token.
    static func sanitizedLoginURL(_ raw: String) -> String {
        DiagnosticRedactor.redactURLs(in: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private enum CodingKeys: String, CodingKey {
        case kind, stage, site, loginURL, loginVariant, component, recognitionEngine, detail, occurredAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decodeIfPresent(FailureKind.self, forKey: .kind) ?? .other
        stage = try container.decodeIfPresent(FailureStage.self, forKey: .stage)
        site = try container.decodeIfPresent(String.self, forKey: .site)
        loginURL = try container.decodeIfPresent(String.self, forKey: .loginURL)
        loginVariant = try container.decodeIfPresent(LoginVariant.self, forKey: .loginVariant)
        component = try container.decodeIfPresent(FailureComponent.self, forKey: .component)
        recognitionEngine = try container.decodeIfPresent(RecognitionEngineKind.self, forKey: .recognitionEngine)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        // A fixed date, not "now": reading the same record twice must give the same value.
        occurredAt = try container.decodeIfPresent(Date.self, forKey: .occurredAt) ?? Date(timeIntervalSince1970: 0)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(stage, forKey: .stage)
        try container.encodeIfPresent(site, forKey: .site)
        try container.encodeIfPresent(loginURL, forKey: .loginURL)
        try container.encodeIfPresent(loginVariant, forKey: .loginVariant)
        try container.encodeIfPresent(component, forKey: .component)
        try container.encodeIfPresent(recognitionEngine, forKey: .recognitionEngine)
        try container.encodeIfPresent(detail, forKey: .detail)
        try container.encode(occurredAt, forKey: .occurredAt)
    }
}
