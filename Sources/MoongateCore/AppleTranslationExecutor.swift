import Foundation
import MoongateMobileCore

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
    var preference: SubtitleTranslationPreference

    init(
        engine: TranslationEngine,
        context: TranslationContext,
        segments: [AppleTranslationSegment],
        preference: SubtitleTranslationPreference = .system
    ) {
        self.engine = engine
        self.context = context
        self.segments = segments
        self.preference = preference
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
    var runtime: SubtitleTranslationRuntime = .installed(lowLatency: true)

    func translate(_ request: AppleTranslationBatchRequest) async throws -> [Int: String] {
        guard request.engine == .appleTranslationLowLatency, request.preference != .configuredAPI else {
            throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationUnsupportedAdapter))
        }
        guard let pair = request.context.subtitlePair else {
            if request.preference == .system {
                if request.context.sourceLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationNeedsSourceLanguage))
                }
                if request.context.targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw MoongateError.translateFailed(CoreL10n.t(L.Core.appleTranslationEmptyTarget))
                }
            }
            throw MoongateError.translateFailed(CoreL10n.language.subtitleRouteLanguage.unknownPair)
        }
        let ids = try AppleTranslationResponseIDs(segments: request.segments)
        let cues = request.segments.map { SubtitleTranslationCue(id: String($0.number), text: $0.text) }
        do {
            let result = try await runtime.translate(cues, pair: pair, preference: request.preference)
            return try ids.translations(from: result.map { ($0.id, $0.text) })
        } catch is CancellationError {
            throw MoongateError.cancelled
        } catch let error as MoongateError {
            throw error
        } catch {
            if Task.isCancelled { throw MoongateError.cancelled }
            throw MoongateError.translateFailed(CoreL10n.language.subtitleRouteLanguage.failure(error))
        }
    }
}
