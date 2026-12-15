import Foundation
import MoongateMobileCore
@testable import Moongate
@testable import MoongateCore

/// A frozen copy of the text routing the app used before every failure carried a classified
/// `Failure`: `DownloadComponentRepair.problem(in:)` and `repair(kind:text:)`, the text
/// fallback of `QueueManager.componentRepair`, of `LibraryWorkspaceModel.liveFailureKind`
/// and of `ViewModel.newDownloadIssue`. The app no longer has it. Tests use it as the
/// reference: for every recorded yt-dlp output, the typed path must give what the text gave.
enum LegacyTextFailureRouting {
    private static let ffmpegMarkers = ["ffmpeg", "ffprobe"]
    private static let runtimeMarkers = ["deno", "javascript runtime", "js runtime", "script runtime"]

    /// The burn-in sentence as it read when this routing was frozen. Records written then
    /// carry it, so the reference keeps recognising it next to today's wording.
    private static let frozenSubtitleComponentMissing = [
        "Burning in subtitles needs the video processing component installed first.",
        "把字幕压进画面需要先安装视频处理组件。",
        "把字幕壓進畫面需要先安裝影片處理元件。",
    ]

    /// `DownloadComponentRepair.problem(in:)`.
    static func problem(in text: String) -> ComponentProblem? {
        let lower = text.lowercased()
        func mentions(_ key: String) -> Bool {
            ResolvedLanguage.allCases.contains { language in
                lower.contains(LocalizedStrings.string(key, language: language).lowercased())
            }
        }
        if frozenSubtitleComponentMissing.contains(where: { lower.contains($0.lowercased()) })
            || mentions(L.Download.failureSubtitleComponentMissing) {
            return .subtitleRenderer
        }
        if mentions(L.Components.preparationFailed) { return .preparation }
        return nil
    }

    /// `DownloadComponentRepair.repair(kind:text:ffmpegMissing:)`.
    static func repair(kind: LinkFailureKind?, text: String, ffmpegMissing: () -> Bool) -> DownloadComponentRepair? {
        switch kind {
        case .componentOutdated:
            return .update(.outdatedDownloader)
        case .componentMissing:
            if let problem = problem(in: text) { return DownloadComponentRepair.repair(for: problem) }
            let lower = text.lowercased()
            if ffmpegMarkers.contains(where: lower.contains) { return .homebrewSheet }
            if runtimeMarkers.contains(where: lower.contains) { return .update(.missingScriptRuntime) }
            if lower.contains("yt-dlp") { return .install }
            return ffmpegMissing() ? .homebrewSheet : .install
        default:
            return nil
        }
    }

    /// The text fallback of `QueueManager.componentRepair` (also the auto repair after a
    /// failed download, which had no typed problem).
    static func queueRepair(reason: String, problem: ComponentProblem? = nil, ffmpegMissing: Bool) -> DownloadComponentRepair? {
        let kind = LinkFailureClassifier.classify(diagnostic: reason)
        if let problem, kind == .componentMissing { return DownloadComponentRepair.repair(for: problem) }
        return repair(kind: kind, text: reason, ffmpegMissing: { ffmpegMissing })
    }

    /// The text fallback of `LibraryWorkspaceModel.liveFailureKind`.
    static func liveKind(reason: String, needsLogin: Bool) -> LinkFailureKind {
        needsLogin ? .loginRequired : LinkFailureClassifier.classify(diagnostic: reason)
    }

    struct AddCard: Equatable {
        let kind: LinkFailureKind?
        let reason: String
        let detail: String?
        let recovery: NewDownloadIssue.Recovery
    }

    /// What `ViewModel.newDownloadIssue` made of a sniff or analyze sentence by its text.
    /// nil for the errors it never classified by text (sign-in, missing binary).
    static func addCard(for legacy: MoongateError) -> AddCard? {
        switch legacy {
        case .sniffFailed(let diagnostic): return addCard(diagnostic: diagnostic, fallbackKind: .unsupported)
        case .analyzeFailed(let diagnostic): return addCard(diagnostic: diagnostic, fallbackKind: .other)
        case .loginRequired, .siteCookieRequired, .binaryNotFound: return nil
        default: return addCard(diagnostic: legacy.localizedDescription, fallbackKind: .other)
        }
    }

    private static func addCard(diagnostic: String, fallbackKind: LinkFailureKind) -> AddCard {
        let classified = LinkFailureClassifier.classify(diagnostic: diagnostic)
        let kind = classified == .other ? fallbackKind : classified
        let sanitized = LinkFailureClassifier.sanitizedReason(diagnostic)
        let detail: String? = sanitized.isEmpty ? nil : sanitized
        switch kind {
        case .network:
            return AddCard(kind: kind, reason: CoreL10n.t(L.Download.failureNetwork), detail: detail, recovery: .retry)
        case .componentMissing:
            return AddCard(kind: kind, reason: CoreL10n.t(L.Download.failureComponentsNeeded), detail: detail, recovery: .components)
        case .componentOutdated:
            return AddCard(kind: kind, reason: CoreL10n.t(L.Download.failureComponentOutdated), detail: detail, recovery: .components)
        case .unsupported:
            if classified == .other, let detail {
                return AddCard(kind: kind, reason: detail, detail: nil, recovery: .none)
            }
            return AddCard(kind: kind, reason: CoreL10n.t(L.Download.failureUnsupported), detail: detail, recovery: .none)
        case .loginRequired, .other:
            if let detail { return AddCard(kind: kind, reason: detail, detail: nil, recovery: .retry) }
            return AddCard(kind: kind, reason: CoreL10n.t(L.Download.failureUnknown), detail: nil, recovery: .retry)
        }
    }

    /// `DownloadComponentRepair.repair(for: NewDownloadIssue)` for an issue without a typed
    /// problem or failure.
    static func addCardRepair(_ card: AddCard, ffmpegMissing: Bool) -> DownloadComponentRepair? {
        guard card.recovery == .components else { return nil }
        return repair(kind: card.kind, text: [card.reason, card.detail ?? ""].joined(separator: " "), ffmpegMissing: { ffmpegMissing })
    }
}
