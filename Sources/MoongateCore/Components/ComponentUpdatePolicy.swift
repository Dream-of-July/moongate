import Foundation

/// A download failure that a component update can fix (see `YtDlpEngine.componentFailureKind`).
public enum ComponentFailureKind: String, Codable, Equatable, Sendable {
    /// yt-dlp could not solve the site's player check although a script runtime exists.
    case outdatedDownloader
    /// No usable script runtime (deno) was found by yt-dlp.
    case missingScriptRuntime
}

/// Pure update rules. No I/O; the manager feeds it the manifest and the release metadata.
public enum ComponentUpdatePolicy {
    /// Scheduled checks run at most once per this interval per component.
    public static let checkInterval: TimeInterval = 24 * 60 * 60

    /// Due when never checked, when the interval has passed, or when the clock moved backwards.
    public static func isCheckDue(
        lastCheckedAt: Date?,
        now: Date,
        interval: TimeInterval = checkInterval
    ) -> Bool {
        guard let lastCheckedAt else { return true }
        let elapsed = now.timeIntervalSince(lastCheckedAt)
        return elapsed < 0 || elapsed >= interval
    }

    /// True when `latest` should replace `installed`. Never downgrades; when either version
    /// cannot be parsed, any difference counts as an update.
    public static func needsUpdate(
        installedVersion: String?,
        latestVersion: String,
        scheme: ComponentVersionScheme
    ) -> Bool {
        guard let installedVersion, !installedVersion.isEmpty else { return true }
        if let order = ComponentVersion.compare(installedVersion, latestVersion, scheme: scheme) {
            return order == .orderedAscending
        }
        return installedVersion != latestVersion
    }

    /// Components to update immediately (bypassing the 24 h gate) after a failure of this kind.
    /// Outdated: yt-dlp, and deno too because yt-dlp may require a newer runtime.
    /// Missing runtime: deno.
    public static func componentsToUpdateNow(for kind: ComponentFailureKind) -> [ManagedComponentID] {
        switch kind {
        case .outdatedDownloader: return [.ytDlp, .deno]
        case .missingScriptRuntime: return [.deno]
        }
    }

    /// Same as above, straight from yt-dlp's stderr. Empty when the failure is unrelated.
    public static func componentsToUpdateNow(afterFailureStderr stderr: String) -> [ManagedComponentID] {
        guard let kind = YtDlpEngine.componentFailureKind(stderr: stderr) else { return [] }
        return componentsToUpdateNow(for: kind)
    }

    public enum Decision: Equatable, Sendable {
        /// Do not contact the network.
        case skip
        /// Fetch the latest release metadata, then install if `needsUpdate`.
        case check
    }

    /// Whether to look for a new release now.
    /// - `urgent`: a failure of an update-fixable kind just happened (gate bypassed).
    public static func decision(
        isManaged: Bool,
        lastCheckedAt: Date?,
        now: Date,
        urgent: Bool
    ) -> Decision {
        if urgent { return .check }
        guard isManaged else { return .skip }
        return isCheckDue(lastCheckedAt: lastCheckedAt, now: now) ? .check : .skip
    }
}
