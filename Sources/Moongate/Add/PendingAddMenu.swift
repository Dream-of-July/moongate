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
/// the same sheets the old flow opened; when the sheet closes and the fix
/// worked, the cards that waited for it are retried once.
@MainActor
enum PendingAddFix {
    /// What a fix does, decided without touching the view model so it can be
    /// checked on its own.
    enum Call: Equatable {
        /// Sign in, then retry these cards if it worked.
        case login(site: String, url: URL?, retrying: [UUID])
        /// Check or update components, then retry these cards if it worked.
        case components(purpose: DependencySetupPurpose, retrying: [UUID])
        case translationSettings
        case localRecognition(queueID: UUID)
        case cloudRecognition(queueID: UUID)
        case retry(UUID)
    }

    static func title(for recovery: NewDownloadIssue.Recovery, localizer: Localizer) -> String? {
        switch recovery {
        case .login: localizer.t(L.Download.actionLogin)
        case .components: localizer.t(L.Download.actionCheckComponents)
        case .translationSettings: localizer.t(L.Download.actionTranslationSettings)
        case .localRecognition, .cloudRecognition: localizer.t(L.Download.actionOpenSettings)
        case .retry, .none: nil
        }
    }

    /// The call for a failed card. `entries` are the add queue's entries:
    /// every failed card waiting for the same sign-in or for components is
    /// retried with it, and an outdated component anywhere among them makes
    /// the component sheet an update.
    static func call(for issue: NewDownloadIssue, entryID: UUID, entries: [AddQueue.Entry]) -> Call {
        switch issue.recovery {
        case .login(let site, let url):
            let waiting = waitingEntryIDs(for: issue.recovery, entryID: entryID, entries: entries)
            return .login(site: site, url: url, retrying: waiting)
        case .components:
            let waiting = waitingEntryIDs(for: issue.recovery, entryID: entryID, entries: entries)
            let issues = [issue] + entries.filter { waiting.contains($0.id) }.compactMap(\.failure)
            return .components(purpose: ViewModel.componentSetupPurpose(for: issues), retrying: waiting)
        case .translationSettings:
            return .translationSettings
        case .localRecognition(let queueID):
            return .localRecognition(queueID: queueID)
        case .cloudRecognition(let queueID):
            return .cloudRecognition(queueID: queueID)
        case .retry, .none:
            return .retry(entryID)
        }
    }

    /// Double-clicking a failed card does the same as its first menu item.
    static func perform(_ issue: NewDownloadIssue, entryID: UUID, adds: AddQueue, model: ViewModel) {
        let retry: @MainActor ([UUID]) -> Void = { [weak adds] ids in adds?.retry(ids) }
        switch call(for: issue, entryID: entryID, entries: adds.entries) {
        case .login(let site, let url, let ids):
            model.beginAddRecovery(.login(site: site, url: url), entryIDs: ids, retry: retry)
        case .components(let purpose, let ids):
            model.beginAddRecovery(.components(purpose: purpose), entryIDs: ids, retry: retry)
        case .translationSettings:
            model.openSettings(paneID: "aiServices")
        case .localRecognition(let queueID):
            model.openLocalASRSettings(forQueuedTaskID: queueID)
        case .cloudRecognition(let queueID):
            model.openCloudASRSettings(forQueuedTaskID: queueID)
        case .retry(let id):
            adds.retry(id)
        }
    }

    /// The clicked card first, then the other failed cards that need the same
    /// fix: the same site for a sign-in, any component problem for components.
    private static func waitingEntryIDs(
        for recovery: NewDownloadIssue.Recovery,
        entryID: UUID,
        entries: [AddQueue.Entry]
    ) -> [UUID] {
        let matching = entries.filter { entry in
            guard entry.id != entryID, let failure = entry.failure else { return false }
            switch (recovery, failure.recovery) {
            case (.login(let site, _), .login(let other, _)):
                return site.caseInsensitiveCompare(other) == .orderedSame
            case (.components, .components):
                return true
            default:
                return false
            }
        }
        return [entryID] + matching.map(\.id)
    }
}
