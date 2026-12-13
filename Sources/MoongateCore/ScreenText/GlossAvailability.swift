import Foundation
import MoongateMobileCore

/// Whether term glosses (名词注释) can be made with the configured translation
/// service.
///
/// A gloss is only shown with a source, and the only web search this build
/// knows is DeepSeek's server-side tool, which exists on DeepSeek's own
/// endpoint. So glosses need the translation service to be the
/// OpenAI-compatible engine pointed at `api.deepseek.com`; the credential
/// stored for that engine is the one used.
public enum GlossAvailability: Sendable, Equatable {
    case available
    case unavailable(Reason)

    public enum Reason: Sendable, Equatable {
        /// The translation service is not DeepSeek's official endpoint.
        case needsDeepSeekOfficial

        /// One short sentence for the person.
        public var text: String { CoreL10n.t(L.Glosses.unavailableReason) }
    }

    /// The host of DeepSeek's own API.
    public static let officialHost = "api.deepseek.com"

    public var isAvailable: Bool { self == .available }

    /// Why not, in words; nil when glosses can be made.
    public var reasonText: String? {
        if case .unavailable(let reason) = self { return reason.text }
        return nil
    }

    /// Decided by the service the translation really uses (the default
    /// service when the translation follows it).
    public static func of(_ settings: AppSettings) -> GlossAvailability {
        let config = settings.effectiveTranslationConfig
        guard config.engine == .openAICompatible, isOfficialEndpoint(config.baseURL) else {
            return .unavailable(.needsDeepSeekOfficial)
        }
        return .available
    }

    /// `https://api.deepseek.com`, with or without a path. Plain http is not
    /// the official service: the credential would travel unprotected.
    static func isOfficialEndpoint(_ baseURL: String) -> Bool {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased() else { return false }
        return host == officialHost && (url.port == nil || url.port == 443)
    }
}
