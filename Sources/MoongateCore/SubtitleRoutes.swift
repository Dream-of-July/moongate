import Foundation
import MoongateMobileCore

public struct LocalSubtitleSelection: Codable, Equatable, Sendable {
    public let preference: SubtitleTranslationPreference
    let restoreSeparateAPI: Bool
    var bypassesPlanner: Bool { preference == .automatic || preference == .appleIntelligence }
}

public extension AppSettings {
    var subtitleTranslationPreference: SubtitleTranslationPreference {
        if effectiveTranslationConfig.engine.requiresCloudConfiguration { return .configuredAPI }
        guard !translationFollowsDefault, let selection = localSubtitleSelection,
              selection.preference != .configuredAPI else { return .system }
        return selection.preference
    }

    // Preserve the exact service slot when temporarily switching a custom API
    // to a local route, even if another API is configured for summaries.
    private var usesSeparateSubtitleAPI: Bool {
        if !translationFollowsDefault {
            if translationEngine.requiresCloudConfiguration { return true }
            if let selection = localSubtitleSelection { return selection.restoreSeparateAPI }
        }
        return !aiEngine.requiresCloudConfiguration
    }

    private var subtitleAPI: LLMEndpointConfig {
        if usesSeparateSubtitleAPI {
            return LLMEndpointConfig(engine: .compatible(with: translationProvider), baseURL: translationBaseURL,
                                     model: translationModel, authToken: translationAuthToken)
        }
        return LLMEndpointConfig(engine: aiEngine, baseURL: aiBaseURL, model: aiModel, authToken: aiAuthToken)
    }

    @discardableResult
    mutating func selectSubtitleTranslation(_ preference: SubtitleTranslationPreference) -> Bool {
        if preference == subtitleTranslationPreference {
            return preference != .configuredAPI || isTranslationConfigured
        }
        let separate = usesSeparateSubtitleAPI
        if preference == .configuredAPI {
            let api = subtitleAPI
            guard api.requiresCloudConfiguration, api.isCloudConfigurationComplete else { return false }
            if separate { translationEngine = api.engine }
            translationFollowsDefault = !separate
            localSubtitleSelection = nil
        } else {
            translationEngine = .appleTranslationLowLatency
            translationFollowsDefault = false
            localSubtitleSelection = .init(preference: preference, restoreSeparateAPI: separate)
        }
        return true
    }

    internal var usesOnDeviceSubtitlePipeline: Bool {
        !translationFollowsDefault && translationEngine == .appleTranslationLowLatency
            && localSubtitleSelection?.bypassesPlanner == true
    }

    func subtitleTranslationRows(context: TranslationContext, language: ResolvedLanguage,
                                 runtime: SubtitleTranslationRuntime = .installed(lowLatency: true)) async -> [SubtitleRoutePresentation] {
        let pair = context.subtitlePair
        let readiness: SubtitleTranslationReadiness?
        if let pair { readiness = await runtime.readiness(pair) } else { readiness = nil }
        let api = subtitleAPI
        return language.subtitleRouteLanguage.rows(pair: pair, readiness: readiness,
                                                   apiConfigured: api.requiresCloudConfiguration && api.isCloudConfigurationComplete,
                                                   systemUsesAPIPlanning: smartTranslationPromptsEnabled
                                                       && effectiveSummaryConfig.engine.requiresCloudConfiguration)
    }
}

public extension TranslationContext {
    var subtitlePair: SubtitleTranslationPair? {
        sourceLanguage.flatMap { SubtitleTranslationPair(from: $0, to: targetLanguage) }
    }
}

public extension ResolvedLanguage {
    var subtitleRouteLanguage: SubtitleRouteLanguage {
        switch self {
        case .en: .en
        case .zhHans: .zhHans
        case .zhHant: .zhHant
        }
    }
}
