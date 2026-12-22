import Foundation
#if canImport(Translation)
import Translation
#endif

/// Probe and run the same installed strategy. The phone historically uses
/// the platform default, while the Mac explicitly requests low latency.
public struct SubtitleTranslationRuntime: Sendable {
    public typealias Probe = @Sendable (SubtitleTranslationPair) async -> SubtitleTranslationReadiness
    public let readiness: Probe
    private let engines: SubtitleTranslationLocalEngines

    public init(readiness: @escaping Probe, engines: SubtitleTranslationLocalEngines) {
        self.readiness = readiness
        self.engines = engines
    }

    public static func installed(lowLatency: Bool) -> Self {
        let system = InstalledSystemTranslation(lowLatency: lowLatency)
        return Self(readiness: { pair in
            let status = await system.availability(pair)
            return .init(for: pair, system: .selectedStrategy(status),
                         appleIntelligence: OnDeviceSubtitleModel.availability(pair))
        }, engines: .init(system: { cues, pair in
            try await system.translate(cues, pair: pair)
        }, appleIntelligence: { cues, pair in
            try await OnDeviceSubtitleModel.live.translate(cues, pair: pair)
        }))
    }

    public func translate(_ cues: [SubtitleTranslationCue], pair: SubtitleTranslationPair,
                          preference: SubtitleTranslationPreference) async throws -> [SubtitleTranslationCue] {
        try Task.checkCancellation()
        let evidence = pair.source == pair.target || cues.isEmpty ? nil : await readiness(pair)
        return try await engines.translate(cues, pair: pair, preference: preference, readiness: evidence)
    }
}

private struct InstalledSystemTranslation: Sendable {
    let lowLatency: Bool

    func availability(_ pair: SubtitleTranslationPair) async -> SubtitleTranslationAvailability {
        #if canImport(Translation)
        if #available(macOS 26, iOS 26, *) {
            let availability: LanguageAvailability
            #if compiler(>=6.3)
            if #available(macOS 26.4, iOS 26.4, *), lowLatency {
                availability = LanguageAvailability(preferredStrategy: .lowLatency)
            } else { availability = LanguageAvailability() }
            #else
            availability = LanguageAvailability()
            #endif
            let status = await availability.status(from: .init(identifier: pair.source), to: .init(identifier: pair.target))
            switch status {
            case .installed:
                // Pack presence alone cannot establish that a session can run.
                return await session(pair).isReady ? .ready : .unconfirmed
            case .supported: return .needsLanguageDownload
            case .unsupported: return .unsupportedPair
            @unknown default: return .unconfirmed
            }
        }
        #endif
        return .unsupportedPlatform
    }

    #if canImport(Translation)
    @available(macOS 26, iOS 26, *)
    private func session(_ pair: SubtitleTranslationPair) -> TranslationSession {
        let source = Locale.Language(identifier: pair.source)
        let target = Locale.Language(identifier: pair.target)
        #if compiler(>=6.3)
        if #available(macOS 26.4, iOS 26.4, *), lowLatency {
            return TranslationSession(installedSource: source, target: target, preferredStrategy: .lowLatency)
        }
        #endif
        return TranslationSession(installedSource: source, target: target)
    }
    #endif

    func translate(_ cues: [SubtitleTranslationCue], pair: SubtitleTranslationPair) async throws -> [SubtitleTranslationCue] {
        #if canImport(Translation)
        if #available(macOS 26, iOS 26, *) {
            let translator = session(pair)
            guard await translator.isReady else { throw SubtitleTranslationUnavailable.explicit(.system, .unconfirmed) }
            try Task.checkCancellation()
            let requests = cues.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id) }
            return try await translator.translations(from: requests).map {
                guard let id = $0.clientIdentifier else { throw SubtitleTranslationLocalEngines.Failure.invalidResponse }
                return .init(id: id, text: $0.targetText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        #endif
        throw SubtitleTranslationUnavailable.explicit(.system, .unsupportedPlatform)
    }
}
