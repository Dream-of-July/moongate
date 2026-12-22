import Foundation
import MoongateMobileCore
#if compiler(>=6.3) && canImport(Translation)
import Translation
#endif

struct AppleTranslationSegment: Sendable, Equatable {
    var number: Int
    var text: String

    init(number: Int, text: String) {
        self.number = number
        self.text = text
    }
}

struct AppleTranslationBatchRequest: Sendable, Equatable {
    var engine: TranslationEngine
    var context: TranslationContext
    var segments: [AppleTranslationSegment]

    init(
        engine: TranslationEngine,
        context: TranslationContext,
        segments: [AppleTranslationSegment]
    ) {
        self.engine = engine
        self.context = context
        self.segments = segments
    }
}

/// Validate Apple's raw identifier echoes before reducing them to the integer-keyed
/// map used by ConfiguredTranslator. A partial or ambiguous batch is never returned.
struct AppleTranslationResponseIDs {
    private let numbersByEcho: [String: Int]

    init(segments: [AppleTranslationSegment]) throws {
        var ids: [String: Int] = [:]
        for segment in segments {
            guard ids.updateValue(segment.number, forKey: String(segment.number)) == nil else {
                throw Self.invalidResponse
            }
        }
        numbersByEcho = ids
    }

    func translations(from responses: [(id: String?, text: String)]) throws -> [Int: String] {
        var pending = numbersByEcho
        var result: [Int: String] = [:]
        for response in responses {
            guard let id = response.id, let number = pending.removeValue(forKey: id) else {
                throw Self.invalidResponse
            }
            let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw Self.invalidResponse }
            result[number] = text
        }
        guard pending.isEmpty else { throw Self.invalidResponse }
        return result
    }

    private static var invalidResponse: MoongateError {
        .translateFailed(CoreL10n.text(
            en: "The translated lines could not be matched to the original subtitles.",
            zhHans: "译文无法与原字幕逐句对应。",
            zhHant: "譯文無法與原字幕逐句對應。"
        ))
    }
}

protocol AppleTranslationExecuting: Sendable {
    func translate(_ request: AppleTranslationBatchRequest) async throws -> [Int: String]
}

struct DefaultAppleTranslationExecutor: AppleTranslationExecuting {
    init() {}

    func translate(_ request: AppleTranslationBatchRequest) async throws -> [Int: String] {
        let sourceIdentifier = try Self.requiredSourceLanguage(from: request.context)
        let targetIdentifier = try Self.requiredTargetLanguage(from: request.context)

        #if compiler(>=6.3) && canImport(Translation)
        guard #available(macOS 26.0, iOS 26.0, *) else {
            throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationUnsupportedOS))
        }

        let source = Locale.Language(identifier: sourceIdentifier)
        let target = Locale.Language(identifier: targetIdentifier)
        let availability = LanguageAvailability()
        let status = await availability.status(from: source, to: target)

        switch status {
        case .installed:
            return try await executeInstalledTranslation(
                request,
                source: source,
                target: target
            )
        case .supported:
            throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationNeedsLanguageDownload))
        case .unsupported:
            throw MoongateError.translateFailed(CoreL10n.t(
                L.Core.appleTranslationUnsupportedPair,
                sourceIdentifier,
                targetIdentifier
            ))
        @unknown default:
            throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationUnknownPair))
        }
        #else
        throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationFrameworkMissing))
        #endif
    }

    private static func requiredSourceLanguage(from context: TranslationContext) throws -> String {
        let identifier = context.sourceLanguage?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !identifier.isEmpty else {
            throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationNeedsSourceLanguage))
        }
        return identifier
    }

    private static func requiredTargetLanguage(from context: TranslationContext) throws -> String {
        let identifier = context.targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else {
            throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationEmptyTarget))
        }
        return identifier
    }
}

#if compiler(>=6.3) && canImport(Translation)
@available(macOS 26.0, iOS 26.0, *)
private func executeInstalledTranslation(
    _ request: AppleTranslationBatchRequest,
    source: Locale.Language,
    target: Locale.Language
) async throws -> [Int: String] {
    guard !request.segments.isEmpty else { return [:] }

    let session: TranslationSession
    switch request.engine {
    case .appleTranslationLowLatency:
        if #available(macOS 26.4, iOS 26.4, *) {
            session = TranslationSession(
                installedSource: source,
                target: target,
                preferredStrategy: .lowLatency
            )
        } else {
            session = TranslationSession(installedSource: source, target: target)
        }
    case .anthropicCompatible,
         .openAICompatible:
        throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationUnsupportedAdapter))
    }

    let ids = try AppleTranslationResponseIDs(segments: request.segments)
    let translationRequests = request.segments.map { segment in
        TranslationSession.Request(
            sourceText: segment.text,
            clientIdentifier: String(segment.number)
        )
    }

    do {
        try Task.checkCancellation()
        let responses = try await session.translations(from: translationRequests)
        try Task.checkCancellation()
        return try ids.translations(from: responses.map { ($0.clientIdentifier, $0.targetText) })
    } catch let error as MoongateError {
        throw error
    } catch is CancellationError {
        throw MoongateError.cancelled
    } catch {
        throw MoongateError.translateFailed(CoreL10n.t(
            L.Core.appleTranslationExecutionFailed,
            error.localizedDescription
        ))
    }
}
#endif
