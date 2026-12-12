import Foundation
import MoongateMobileCore

/// Reads yt-dlp's raw stderr once and decides the `Failure`.
///
/// It composes the same predicates the engine uses for its sentences
/// (`loginMatch`, `riskControlMessage`, the DRM / script-runtime / outdated
/// checks, and the network / disk / permission markers) in the same order, so
/// the kind always agrees with the sentence the user sees today:
///
/// - sniff and analyze: sign-in → risk control (412) → DRM → missing runtime
///   or outdated → "Requested format is not available" → network → the text
///   rules of `LinkFailureClassifier` on the last ERROR line.
/// - download: sign-in → DRM → missing runtime or outdated → 403 → network →
///   disk full → folder not writable → the same text rules. A 403, disk or
///   permission marker yields to whatever the last ERROR line names; a network
///   marker yields only to an unsupported or missing-component last line, as
///   the shown text always did.
///
/// Pure: no disk, no settings, no clock except `occurredAt`.
public enum FailureClassifier {
    /// - Parameters:
    ///   - host: the link host, lowercased; empty when unknown.
    ///   - hasCookies: whether a saved sign-in exists for the site.
    ///   - denoInstalled: decides "install" (missing) versus "update" (outdated)
    ///     when yt-dlp could not solve the player check.
    ///   - stage: `.download` uses the download rules; every other stage the
    ///     sniff/analyze rules.
    public static func classify(
        stderr: String,
        host: String,
        hasCookies: Bool,
        denoInstalled: Bool,
        stage: FailureStage,
        occurredAt: Date = Date()
    ) -> Failure {
        let detail = YtDlpEngine.summarizeStderr(stderr)
        func make(
            _ kind: FailureKind,
            component: FailureComponent? = nil,
            site: String? = nil,
            variant: LoginVariant? = nil
        ) -> Failure {
            Failure(
                kind: kind, stage: stage, site: site, loginVariant: variant,
                component: component, detail: detail, occurredAt: occurredAt
            )
        }

        if let login = YtDlpEngine.loginMatch(stderr: stderr, host: host, hasCookies: hasCookies) {
            return make(.loginRequired, site: login.site, variant: login.variant)
        }
        let isDownload = stage == .download
        if !isDownload, YtDlpEngine.riskControlMessage(stderr: stderr, host: host) != nil {
            return make(.rateLimited)
        }
        if YtDlpEngine.isDRMProtectedFailure(stderr) {
            return make(.drmProtected)
        }
        if let cause = componentCause(stderr: stderr) {
            // Today's sentence depends on deno alone, whichever check fired.
            return denoInstalled
                ? make(.componentOutdated, component: cause == .missingScriptRuntime ? .deno : .ytDlp)
                : make(.componentMissing, component: .deno)
        }
        if isDownload {
            // These four markers are searched in all of stderr, but the shown text is the
            // sentence plus the last ERROR line, and that is what the kind always came from.
            // The 403, disk-full and not-writable sentences carry no marker of their own, so
            // a marker on the last line decides. The network sentence is itself a network
            // marker, which only the unsupported and missing-component markers outrank.
            let lastLine = LinkFailureClassifier.classify(diagnostic: detail)
            if stderr.contains("HTTP Error 403") || stderr.contains("403 Forbidden") {
                return lastLine == .other ? make(.accessDenied) : fallback(detail: detail, make: make)
            }
            if YtDlpEngine.isLikelyNetworkError(stderr) {
                return lastLine == .unsupported || lastLine == .componentMissing
                    ? fallback(detail: detail, make: make)
                    : make(.network)
            }
            if YtDlpEngine.isLikelyDiskFullError(stderr) {
                return lastLine == .other ? make(.diskFull) : fallback(detail: detail, make: make)
            }
            if YtDlpEngine.isLikelyWritePermissionError(stderr) {
                return lastLine == .other ? make(.folderNotWritable) : fallback(detail: detail, make: make)
            }
        } else {
            if stderr.contains("Requested format is not available") { return make(.rateLimited) }
            if YtDlpEngine.isLikelyNetworkError(stderr) { return make(.network) }
        }
        return fallback(detail: detail, make: make)
    }

    /// The component-fixable cause, by the same rules as the user-facing
    /// sentence: DRM first (nothing to fix), then missing runtime, then outdated.
    /// Does not look at the disk.
    public static func componentCause(stderr: String) -> ComponentFailureKind? {
        if YtDlpEngine.isDRMProtectedFailure(stderr) { return nil }
        if YtDlpEngine.isMissingScriptRuntimeFailure(stderr) { return .missingScriptRuntime }
        if YtDlpEngine.isOutdatedDownloaderFailure(stderr) { return .outdatedDownloader }
        return nil
    }

    /// No specific rule matched. Today the UI then classifies the raw ERROR
    /// line by text; doing the same here keeps the kind identical.
    private static func fallback(
        detail: String,
        make: (FailureKind, FailureComponent?, String?, LoginVariant?) -> Failure
    ) -> Failure {
        switch LinkFailureClassifier.classify(diagnostic: detail) {
        case .unsupported: return make(.unsupported, nil, nil, nil)
        case .componentMissing: return make(.componentMissing, component(mentionedIn: detail), nil, nil)
        case .componentOutdated: return make(.componentOutdated, .ytDlp, nil, nil)
        case .network: return make(.network, nil, nil, nil)
        case .loginRequired, .other: return make(.other, nil, nil, nil)
        }
    }

    /// The component a free-form line names, checked in the order the component
    /// repair has always read the text: ffmpeg, then the script runtime, then yt-dlp.
    static func component(mentionedIn line: String) -> FailureComponent? {
        let lower = line.lowercased()
        if lower.contains("ffmpeg") || lower.contains("ffprobe") { return .ffmpeg }
        let runtimeMarkers = ["deno", "javascript runtime", "js runtime", "script runtime"]
        if runtimeMarkers.contains(where: lower.contains) { return .deno }
        if lower.contains("yt-dlp") { return .ytDlp }
        return nil
    }
}
