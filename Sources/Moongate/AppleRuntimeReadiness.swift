import Foundation
import MoongateCore

struct AppleRuntimeReadinessEvaluator: TranslationRuntimeReadinessEvaluating {
    var runtime: SubtitleTranslationRuntime = .installed(lowLatency: true)

    func readiness(for request: TranslationRuntimeReadinessRequest) async -> TranslationReadiness {
        guard !request.engine.requiresCloudConfiguration else { return request.fallbackReadiness }
        guard let pair = request.context.subtitlePair else {
            let missingTarget = request.context.targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return .init(issues: [.init(kind: missingTarget ? .unsupportedLanguagePair : .needsRuntimeVerification,
                                       message: CoreL10n.language.subtitleRouteLanguage.unknownPair)])
        }
        let evidence = await runtime.readiness(pair)
        switch SubtitleTranslationPolicy.resolve(request.preference, pair: pair, readiness: evidence) {
        case .unchanged, .local: return .ready
        case .configuredAPIRequiresAuthorization: return request.fallbackReadiness
        case let .unavailable(issue):
            let kind: TranslationReadinessIssue.Kind
            switch issue {
            case .explicit(_, .needsLanguageDownload), .automatic(.needsLanguageDownload, _): kind = .needsLanguageDownload
            case .explicit(_, .unsupportedPair): kind = .unsupportedLanguagePair
            default: kind = .needsRuntimeVerification
            }
            return .init(issues: [.init(kind: kind, message: CoreL10n.language.subtitleRouteLanguage.failure(issue))])
        }
    }
}
