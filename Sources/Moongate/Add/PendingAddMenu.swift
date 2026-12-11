import AppKit
import MoongateCore
import SwiftUI

/// The context menu of a link that is still being added: its fix, Retry,
/// and the way out.
struct PendingAddMenu: View {
    let entry: AddQueue.Entry
    let adds: AddQueue
    let model: ViewModel
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        if case .failed(let issue) = entry.state {
            if let title = PendingAddFix.title(for: issue.recovery, localizer: localizer) {
                Button(title) { PendingAddFix.perform(issue, entryID: entry.id, adds: adds, model: model) }
            }
            Button(localizer.t(L.Common.retry)) { adds.retry(entry.id) }
            Divider()
            copyLink
            Button(localizer.t(L.Add.remove)) { adds.remove(entry.id) }
        } else {
            copyLink
            Button(localizer.t(L.Add.cancelAdd)) { adds.remove(entry.id) }
        }
    }

    private var copyLink: some View {
        Button(localizer.t(L.Library.copySourceLink)) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.link, forType: .string)
        }
    }
}

/// What helps a link that could not be read. Signing in and components open
/// the same sheets the old flow opens; afterwards the link is retried from
/// its card.
@MainActor
enum PendingAddFix {
    static func title(for recovery: NewDownloadIssue.Recovery, localizer: Localizer) -> String? {
        switch recovery {
        case .login: localizer.t(L.Download.actionLogin)
        case .components: localizer.t(L.Download.actionCheckComponents)
        case .translationSettings: localizer.t(L.Download.actionTranslationSettings)
        case .localRecognition, .cloudRecognition: localizer.t(L.Download.actionOpenSettings)
        case .retry, .none: nil
        }
    }

    /// Double-clicking a failed card does the same as its first menu item.
    static func perform(_ issue: NewDownloadIssue, entryID: UUID, adds: AddQueue, model: ViewModel) {
        switch issue.recovery {
        case .login(let site, let url):
            model.openLoginForQueueItem(site: site, loginURL: url)
        case .components:
            model.prepareDependencySetup(purpose: issue.kind == .componentOutdated ? .update : .setup)
            model.showDependencySetup = true
        case .translationSettings:
            model.openSettings(paneID: "aiServices")
        case .localRecognition(let queueID):
            model.openLocalASRSettings(forQueuedTaskID: queueID)
        case .cloudRecognition(let queueID):
            model.openCloudASRSettings(forQueuedTaskID: queueID)
        case .retry, .none:
            adds.retry(entryID)
        }
    }
}
