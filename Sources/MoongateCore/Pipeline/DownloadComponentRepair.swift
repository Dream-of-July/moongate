import Foundation

/// Which component problem an add card's failure is, when the code that produced it knows.
public enum ComponentProblem: Equatable, Sendable {
    /// Burning subtitles needs an ffmpeg that can render them (libass, Homebrew's ffmpeg-full).
    /// A plain ffmpeg that can only merge does not help.
    case subtitleRenderer
    /// The app could not prepare yt-dlp and deno before a read or a download.
    case preparation
}

/// What fixes a failure that names a download component. yt-dlp and deno are prepared by
/// the app; ffmpeg still comes from Homebrew, so only it opens the component sheet.
public enum DownloadComponentRepair: Equatable, Sendable {
    /// Outdated downloader, or deno missing/too old: update right away (`updateNow`).
    case update(ComponentFailureKind)
    /// yt-dlp itself is missing: install the managed copy (`ensureReady`).
    case install
    /// ffmpeg is the missing piece: open the existing Homebrew guidance.
    case homebrewSheet

    /// Whether the app can do this repair itself, without a sheet.
    public var isAutomatic: Bool { self != .homebrewSheet }

    /// One automatic repair that fixes all of these: an outdated downloader's update also
    /// installs whatever is missing, then installing yt-dlp (which prepares deno too), then
    /// the runtime alone. nil when none of them is automatic.
    public static func covering(_ repairs: [DownloadComponentRepair]) -> DownloadComponentRepair? {
        if repairs.contains(.update(.outdatedDownloader)) { return .update(.outdatedDownloader) }
        if repairs.contains(.install) { return .install }
        if repairs.contains(.update(.missingScriptRuntime)) { return .update(.missingScriptRuntime) }
        return nil
    }

    /// The repair for a typed component problem.
    public static func repair(for problem: ComponentProblem) -> DownloadComponentRepair {
        switch problem {
        case .subtitleRenderer: return .homebrewSheet
        case .preparation: return .install
        }
    }

    /// The repair for a classified failure. Only component kinds have one.
    /// `ffmpegMissing` is asked only when the failure does not say which component.
    public static func repair(for failure: Failure, ffmpegMissing: () -> Bool) -> DownloadComponentRepair? {
        switch failure.kind {
        case .componentOutdated:
            return .update(.outdatedDownloader)
        case .componentMissing:
            switch failure.component {
            case .preparation?: return repair(for: .preparation)
            case .subtitleRenderer?: return repair(for: .subtitleRenderer)
            case .ffmpeg?: return .homebrewSheet
            case .deno?: return .update(.missingScriptRuntime)
            case .ytDlp?: return .install
            case .unrecognized?, nil: return ffmpegMissing() ? .homebrewSheet : .install
            }
        default:
            return nil
        }
    }

    /// The repair for a failed download. Every failure an update can fix is classified
    /// where it happens (the yt-dlp boundary, component preparation, a missing binary), so
    /// an error without a classified failure has no component repair.
    public static func repair(for error: Error, ffmpegMissing: () -> Bool) -> DownloadComponentRepair? {
        error.moongateFailure.flatMap { repair(for: $0, ffmpegMissing: ffmpegMissing) }
    }
}

/// Preparing failed and there was no Homebrew/PATH copy to fall back on.
public struct ComponentPreparationFailed: Error, Equatable, Sendable {
    public let reason: String

    public init(reason: String) {
        self.reason = reason
    }

    /// The sanitized cause, safe to show (no paths, tokens or query strings).
    public var shownReason: String { LinkFailureClassifier.sanitizedReason(reason) }

    /// The queue's failure text: the marker sentence (it keeps the components fix action and
    /// is recognised as `ComponentProblem.preparation`) followed by the cause.
    public var queueReason: String {
        let marker = CoreL10n.t(L.Components.preparationFailed)
        return shownReason.isEmpty ? marker : marker + " " + shownReason
    }

    /// The same failure, classified where it happened. `Failure` redacts the detail.
    public var classified: Failure {
        Failure(
            kind: .componentMissing, stage: .prepareComponents, component: .preparation, detail: reason
        )
    }
}

/// What a card or queue item shows while it waits for components. The app names it
/// `ComponentService.Activity`.
public struct ComponentActivity: Equatable, Sendable {
    public enum Purpose: Equatable, Sendable {
        case preparing
        case updating
    }

    public var purpose: Purpose
    public var component: ManagedComponentID?
    /// 0...1 across all components of this operation; nil before the first report.
    public var fraction: Double?

    public init(purpose: Purpose, component: ManagedComponentID?, fraction: Double?) {
        self.purpose = purpose
        self.component = component
        self.fraction = fraction
    }

    /// 「正在准备下载组件…」 or 「正在更新下载组件…」, with the percentage once known.
    @MainActor
    public func line(_ localizer: Localizer) -> String {
        Self.line(localizer.t(purpose == .preparing ? L.Components.preparing : L.Components.updating), fraction)
    }

    /// The same line in the core language (queue status text is written outside views).
    public func line() -> String {
        Self.line(CoreL10n.t(purpose == .preparing ? L.Components.preparing : L.Components.updating), fraction)
    }

    private static func line(_ base: String, _ fraction: Double?) -> String {
        guard let fraction, fraction > 0 else { return base }
        return base + " \(Int((fraction * 100).rounded()))%"
    }
}
