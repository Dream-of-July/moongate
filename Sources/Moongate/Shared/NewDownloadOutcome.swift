import Foundation
#if canImport(MoongateCore)
import MoongateCore
#endif

/// One line in the new-download sheet's result list: either a link that could
/// not start (it stays in the input so retrying is one click) or a download
/// that was added but still needs something from the person.
struct NewDownloadIssue: Identifiable, Equatable, Sendable {
    /// The single recovery action offered next to the reason.
    enum Recovery: Equatable, Sendable {
        /// Open the site's sign-in sheet; the link is retried afterwards.
        case login(site: String, url: URL?)
        /// Open the existing component setup sheet; the link is retried afterwards.
        case components
        /// Try the same link again.
        case retry
        /// Open the translation service settings.
        case translationSettings
        /// Open the capability sheet for a task that waits for on-device recognition.
        case localRecognition(queueID: UUID)
        /// Open the service editor for a task that waits for cloud recognition.
        case cloudRecognition(queueID: UUID)
        /// Informational only.
        case none
    }

    let id: UUID
    /// The pasted link. Empty for notices that are not tied to a single link.
    let url: String
    let host: String
    let title: String?
    /// A short, already localized and sanitized explanation.
    let reason: String
    /// The sanitized downloader line behind `reason`, shown only as a tooltip.
    let detail: String?
    let kind: LinkFailureKind?
    let recovery: Recovery
    /// `true` when nothing was added for this link, so it stays in the input.
    let keepsLink: Bool
    /// Which component problem this is, when the code that wrote it knows; the fix action
    /// routes by it before reading the text.
    let componentProblem: ComponentProblem?
    /// The classified failure behind this issue, when the engine classified it. The fix
    /// action reads it before the text.
    let failure: MoongateCore.Failure?

    init(
        id: UUID = UUID(),
        url: String,
        host: String,
        title: String? = nil,
        reason: String,
        detail: String? = nil,
        kind: LinkFailureKind? = nil,
        recovery: Recovery,
        keepsLink: Bool,
        componentProblem: ComponentProblem? = nil,
        failure: MoongateCore.Failure? = nil
    ) {
        self.componentProblem = componentProblem
        self.failure = failure
        self.id = id
        self.url = url
        self.host = host
        self.title = title
        self.reason = reason
        self.detail = detail
        self.kind = kind
        self.recovery = recovery
        self.keepsLink = keepsLink
    }
}

/// The structured outcome of one "Download" press. The sheet reads this value
/// instead of guessing from transient notice strings.
struct NewDownloadResult: Equatable, Sendable {
    /// Downloads that were added and are running or waiting for a slot.
    var startedCount = 0
    /// Links skipped because the same video is already in progress.
    var duplicateCount = 0
    var issues: [NewDownloadIssue] = []
    /// The batch was cancelled or replaced before it finished.
    var wasCancelled = false

    /// Links that still need to be tried again, in input order.
    var remainingLinks: [String] {
        var seen = Set<String>()
        return issues.compactMap { issue -> String? in
            guard issue.keepsLink, !issue.url.isEmpty, seen.insert(issue.url).inserted else { return nil }
            return issue.url
        }
    }

    /// Nothing is left for the person to do in the sheet.
    var isCompleteSuccess: Bool {
        !wasCancelled && issues.isEmpty && startedCount + duplicateCount > 0
    }
}

/// Progress of the batch that is currently being resolved.
struct NewDownloadProgress: Equatable, Sendable {
    let current: Int
    let total: Int
}

/// Links the library hands to the add popover, such as "download again".
/// Only the links travel: the subtitle choice is made in the popover.
struct NewDownloadCarryover: Equatable, Sendable {
    var text: String
}
