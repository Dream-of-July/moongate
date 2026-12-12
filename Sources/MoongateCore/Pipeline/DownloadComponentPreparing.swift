import Foundation

/// What the download pipeline asks of the app's component owner (yt-dlp and deno). The app's
/// `ComponentService` is the real one.
@MainActor
public protocol DownloadComponentPreparing: AnyObject {
    /// What the version of each managed component is right now, as far as the owner knows.
    var versionStamp: [ManagedComponentID: String] { get }
    /// No ffmpeg able to merge downloaded streams.
    func isMergingFFmpegMissing() -> Bool
    /// Makes yt-dlp and deno ready before a download; throws `ComponentPreparationFailed`.
    func prepareForDownload(onActivity: (@MainActor (ComponentActivity) -> Void)?) async throws
    /// Runs an automatic repair and says whether a retry could help.
    func repairOutcome(
        _ repair: DownloadComponentRepair,
        onActivity: (@MainActor (ComponentActivity) -> Void)?
    ) async -> ComponentRepairOutcome
}

/// What a repair did, as far as retrying is concerned.
public enum ComponentRepairOutcome: Equatable, Sendable {
    /// Something was installed or updated.
    case changed
    /// Already the latest: nothing changed now, though it may have changed meanwhile.
    case unchanged
    /// The update failed, or every component is an environment override the app never replaces.
    case failed
    /// The caller stopped waiting (its task was cancelled). The repair itself goes on.
    case cancelled

    /// The person asked for this repair: try once more unless it could not have helped.
    public var allowsRequestedRetry: Bool { self == .changed || self == .unchanged }

    public static func of(_ outcomes: [ComponentUpdateOutcome]) -> ComponentRepairOutcome {
        var sawChange = false
        var sawFailure = false
        var allOverridden = !outcomes.isEmpty
        for outcome in outcomes {
            switch outcome {
            case .installed, .updated:
                sawChange = true
                allOverridden = false
            case .failed:
                sawFailure = true
                allOverridden = false
            case .overriddenByEnvironment:
                break
            case .alreadyCurrent, .notDue:
                allOverridden = false
            }
        }
        if sawChange { return .changed }
        if sawFailure || allOverridden { return .failed }
        return .unchanged
    }
}
