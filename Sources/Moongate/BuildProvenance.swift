import Foundation

/// Privacy-safe build identity shown in About and embedded by `build.sh`.
/// It never includes checkout paths, environment variables, or credentials.
struct BuildProvenance: Equatable, Sendable {
    let version: String
    let build: String
    let revision: String
    let isDirty: Bool
    let timestamp: String?

    init(infoDictionary: [String: Any]) {
        version = infoDictionary["CFBundleShortVersionString"] as? String ?? "0.0.0"
        build = infoDictionary["CFBundleVersion"] as? String ?? "0"
        revision = Self.normalizedRevision(
            infoDictionary["MoongateBuildRevision"] as? String
        )
        isDirty = infoDictionary["MoongateBuildDirty"] as? Bool ?? false
        timestamp = Self.nonemptyString(
            infoDictionary["MoongateBuildTimestamp"] as? String
        )
    }

    static var current: Self {
        Self(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    var shortRevision: String {
        revision == "unknown" ? revision : String(revision.prefix(10))
    }

    var commitLabel: String {
        guard isDirty, shortRevision != "unknown" else { return shortRevision }
        return "\(shortRevision)-dirty"
    }

    /// The line shown in About; nil for a build without a stamp.
    var displayLabel: String? {
        shortRevision == "unknown" ? nil : commitLabel
    }

    private static func normalizedRevision(_ value: String?) -> String {
        guard let value = nonemptyString(value),
              value.range(of: #"^[0-9a-fA-F]{7,64}$"#, options: .regularExpression) != nil else {
            return "unknown"
        }
        return value.lowercased()
    }

    private static func nonemptyString(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
