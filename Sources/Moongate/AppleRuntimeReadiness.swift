import Foundation
#if canImport(Translation)
import Translation
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

struct AppleRuntimeReadinessEvaluator: TranslationRuntimeReadinessEvaluating {
    func readiness(for request: TranslationRuntimeReadinessRequest) async -> TranslationReadiness {
        switch request.engine {
        case .anthropicCompatible, .openAICompatible:
            return request.fallbackReadiness
        case .appleTranslationLowLatency:
            return await appleTranslationReadiness(for: request)
        }
    }

    private func appleTranslationReadiness(
        for request: TranslationRuntimeReadinessRequest
    ) async -> TranslationReadiness {
        #if canImport(Translation)
        guard #available(macOS 26.0, iOS 26.0, *) else {
            return TranslationReadiness(issues: [
                TranslationReadinessIssue(
                    kind: .needsRuntimeVerification,
                    message: CoreL10n.t(L.Core.appleTranslationUnsupportedOS)
                )
            ])
        }
        guard let source = request.context.sourceLanguage.flatMap(language(from:)) else {
            return TranslationReadiness(issues: [
                TranslationReadinessIssue(
                    kind: .needsRuntimeVerification,
                    message: CoreL10n.t(L.Core.appleTranslationNeedsSourceLanguage)
                )
            ])
        }
        guard let target = language(from: request.context.targetLanguage) else {
            return TranslationReadiness(issues: [
                TranslationReadinessIssue(kind: .unsupportedLanguagePair)
            ])
        }
        let availability = LanguageAvailability()
        let status = await availability.status(from: source, to: target)

        switch status {
        case .installed:
            return .ready
        case .supported:
            return TranslationReadiness(issues: [
                TranslationReadinessIssue(
                    kind: .needsLanguageDownload,
                    message: CoreL10n.t(L.Core.appleTranslationNeedsLanguageDownload)
                )
            ])
        case .unsupported:
            return TranslationReadiness(issues: [
                CoreL10n.issue(.unsupportedLanguagePair)
            ])
        @unknown default:
            return request.fallbackReadiness
        }
        #else
        return TranslationReadiness(issues: [
            TranslationReadinessIssue(
                kind: .needsRuntimeVerification,
                message: CoreL10n.t(L.Core.appleTranslationFrameworkMissing)
            )
        ])
        #endif
    }

    private func language(from identifier: String) -> Locale.Language? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Locale.Language(identifier: trimmed)
    }
}
