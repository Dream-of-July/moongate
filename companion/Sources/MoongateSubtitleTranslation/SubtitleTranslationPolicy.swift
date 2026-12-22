import Foundation

public enum SubtitleTranslationPreference: String, CaseIterable, Codable, Sendable {
    case automatic, system, appleIntelligence, configuredAPI
}

public struct SubtitleTranslationPair: Equatable, Sendable {
    public let source: String
    public let target: String

    public init?(from source: String, to target: String) {
        guard let source = Self.tag(source), let target = Self.tag(target) else { return nil }
        self.source = source
        self.target = target
    }

    // Compare spellings without folding distinct scripts or regions together.
    private static func tag(_ raw: String) -> String? {
        let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-")
        let parts = tag.utf8.split(separator: 45, omittingEmptySubsequences: false)
        func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
        guard tag.utf8.count <= 63, let language = parts.first, (2...8).contains(language.count),
              language.allSatisfy(isLetter),
              !["auto", "und", "mul", "zxx"].contains(String(decoding: language, as: UTF8.self).lowercased()),
              parts.dropFirst().allSatisfy({ (1...8).contains($0.count) && $0.allSatisfy {
                  isLetter($0) || (48...57).contains($0)
              } }) else { return nil }
        return tag.lowercased()
    }
}

public enum SubtitleTranslationAvailability: Equatable, Sendable {
    case ready, needsLanguageDownload, unsupportedPair, unsupportedPlatform
    case deviceIneligible, modelDisabled, modelNotReady, unconfirmed
}

public enum SubtitleTranslationLocalRoute: Equatable, Sendable {
    case system, appleIntelligence
}

public struct SubtitleTranslationReadiness: Equatable, Sendable {
    public enum SystemEvidence: Sendable {
        case selectedStrategy(SubtitleTranslationAvailability)
        case languagePackOnly
    }

    public let pair: SubtitleTranslationPair
    fileprivate let system: SubtitleTranslationAvailability
    fileprivate let appleIntelligence: SubtitleTranslationAvailability

    public init(for pair: SubtitleTranslationPair, system: SystemEvidence,
                appleIntelligence: SubtitleTranslationAvailability) {
        self.pair = pair
        switch system {
        case let .selectedStrategy(status): self.system = status
        case .languagePackOnly: self.system = .unconfirmed
        }
        self.appleIntelligence = appleIntelligence
    }
}

public enum SubtitleTranslationUnavailable: Error, Equatable, Sendable {
    case explicit(SubtitleTranslationLocalRoute, SubtitleTranslationAvailability)
    case automatic(system: SubtitleTranslationAvailability, appleIntelligence: SubtitleTranslationAvailability)
}

public enum SubtitleTranslationResolution: Equatable, Sendable {
    case unchanged
    case local(SubtitleTranslationLocalRoute)
    case configuredAPIRequiresAuthorization
    case unavailable(SubtitleTranslationUnavailable)
}

public enum SubtitleTranslationPolicy {
    /// Pure selection. A caller is responsible for supplying fresh evidence scoped
    /// to the actual intended strategy. A different language pair is never proof.
    public static func resolve(_ preference: SubtitleTranslationPreference, pair: SubtitleTranslationPair,
                               readiness: SubtitleTranslationReadiness? = nil) -> SubtitleTranslationResolution {
        if pair.source == pair.target { return .unchanged }
        let current = readiness.flatMap { $0.pair == pair ? $0 : nil }
        let system = current?.system ?? .unconfirmed
        let model = current?.appleIntelligence ?? .unconfirmed
        switch preference {
        case .automatic:
            if system == .ready { return .local(.system) }
            if model == .ready { return .local(.appleIntelligence) }
            return .unavailable(.automatic(system: system, appleIntelligence: model))
        case .system:
            return system == .ready ? .local(.system) : .unavailable(.explicit(.system, system))
        case .appleIntelligence:
            return model == .ready ? .local(.appleIntelligence) : .unavailable(.explicit(.appleIntelligence, model))
        case .configuredAPI:
            return .configuredAPIRequiresAuthorization
        }
    }
}

/// A cue ID comes from the caller's selected subtitle edition, not from an
/// engine response's position. Engines must return each ID with its own text.
/// Timing and speaker metadata remain with the caller's original cue.
public struct SubtitleTranslationCue: Equatable, Sendable, Encodable {
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

public struct SubtitleTranslationLocalEngines: Sendable {
    public typealias Engine = @Sendable ([SubtitleTranslationCue], SubtitleTranslationPair) async throws -> [SubtitleTranslationCue]

    public enum Failure: Error, Equatable, Sendable {
        case configuredAPIRequiresAuthorization, invalidInput, invalidResponse
    }

    private let system: Engine
    private let appleIntelligence: Engine

    public init(system: @escaping Engine, appleIntelligence: @escaping Engine) {
        self.system = system
        self.appleIntelligence = appleIntelligence
    }

    /// No external-service engine exists here. One verified local route runs
    /// at most once. Publish a complete, one-to-one result in request order,
    /// or fail without returning any of it.
    public func translate(_ cues: [SubtitleTranslationCue], pair: SubtitleTranslationPair,
                          preference: SubtitleTranslationPreference,
                          readiness: SubtitleTranslationReadiness?) async throws -> [SubtitleTranslationCue] {
        try Task.checkCancellation()
        guard !cues.isEmpty else { return cues }
        let requestIndex = try Self.index(cues)
        try Task.checkCancellation()
        let engine: Engine
        switch SubtitleTranslationPolicy.resolve(preference, pair: pair, readiness: readiness) {
        case .unchanged: return cues
        case .configuredAPIRequiresAuthorization: throw Failure.configuredAPIRequiresAuthorization
        case let .unavailable(issue): throw issue
        case .local(.system): engine = system
        case .local(.appleIntelligence): engine = appleIntelligence
        }
        let result = try await engine(cues, pair)
        try Task.checkCancellation()
        return try Self.ordered(result, for: cues, requestIndex: requestIndex)
    }

    static func index(_ cues: [SubtitleTranslationCue]) throws -> [String: Int] {
        var requestIndex: [String: Int] = [:]
        for (index, cue) in cues.enumerated() {
            guard !cue.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  requestIndex.updateValue(index, forKey: cue.id) == nil else {
                throw Failure.invalidInput
            }
        }
        return requestIndex
    }

    static func ordered(_ result: [SubtitleTranslationCue], for cues: [SubtitleTranslationCue],
                        requestIndex: [String: Int]) throws -> [SubtitleTranslationCue] {
        guard result.count == cues.count else { throw Failure.invalidResponse }
        var ordered = [SubtitleTranslationCue?](repeating: nil, count: cues.count)
        for cue in result {
            // IDs are opaque: don't accept case changes, trimming, or even
            // a different UTF-8 spelling that Swift String considers equal.
            guard let index = requestIndex[cue.id], cue.id.utf8.elementsEqual(cues[index].id.utf8),
                  ordered[index] == nil,
                  !cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure.invalidResponse
            }
            ordered[index] = SubtitleTranslationCue(id: cues[index].id, text: cue.text)
        }
        try Task.checkCancellation()
        // An equal count with no duplicates or foreign IDs fills every slot.
        return ordered.compactMap { $0 }
    }
}
