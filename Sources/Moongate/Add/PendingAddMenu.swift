import AppKit
import MoongateCore
import SwiftUI

/// The context menu of a link that is still being added: its fix, Retry,
/// and the way out. A link that is not supported gets no Retry: it would
/// only fail again.
struct PendingAddMenu: View {
    let entry: AddQueue.Entry
    let adds: AddQueue
    let model: ViewModel
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        if case .failed(let issue) = entry.state {
            if let title = PendingAddFix.title(for: issue, adds: adds, model: model, localizer: localizer) {
                Button(title) { PendingAddFix.perform(issue, entryID: entry.id, adds: adds, model: model) }
            }
            if PendingAddFix.canRetry(issue) {
                Button(localizer.t(L.Common.retry)) { adds.retry(entry.id) }
            }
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

/// What helps a link that could not be read. Signing in and ffmpeg open the same sheets
/// the old flow opened; when the sheet closes and the fix worked, the cards that waited for
/// it are retried once. yt-dlp and deno are updated by the app itself, on the cards.
@MainActor
enum PendingAddFix {
    /// What a fix does, decided without touching the view model so it can be
    /// checked on its own.
    enum Call: Equatable {
        /// Sign in, then retry these cards if it worked.
        case login(site: String, url: URL?, retrying: [UUID])
        /// yt-dlp or deno: update or install them, then retry these cards once unless the
        /// repair failed or the environment overrides the component.
        case repairComponents(DownloadComponentRepair, retrying: [UUID])
        /// ffmpeg from Homebrew: open the component sheet, then retry these cards if it worked.
        case componentSheet(retrying: [UUID])
        case translationSettings
        case localRecognition(queueID: UUID)
        case cloudRecognition(queueID: UUID)
        case retry(UUID)
        /// A link that is not supported: nothing helps, so nothing is done.
        case unavailable
    }

    /// Whether trying the link again could work. An unsupported link fails the same way.
    static func canRetry(_ issue: NewDownloadIssue) -> Bool {
        if case .none = issue.recovery { return false }
        return true
    }

    /// The fix's title for a failed link, saying what the fix does. An outdated component
    /// is updated; a missing one is prepared again by the app itself (`repair` is
    /// automatic) or installed from the component sheet.
    static func title(
        for issue: NewDownloadIssue, repair: DownloadComponentRepair? = nil, localizer: Localizer
    ) -> String? {
        title(
            for: issue.recovery, componentsOutdated: issue.kind == .componentOutdated,
            repairsAutomatically: repair?.isAutomatic == true, localizer: localizer
        )
    }

    /// The same, with the repair the click would make.
    static func title(
        for issue: NewDownloadIssue, adds: AddQueue, model: ViewModel, localizer: Localizer
    ) -> String? {
        let repair: DownloadComponentRepair?
        if case .components = issue.recovery, issue.kind != .componentOutdated, adds.components != nil {
            repair = DownloadComponentRepair.repair(for: issue) { model.components.isMergingFFmpegMissing() }
        } else {
            // Without component management the sheet is the only fix.
            repair = nil
        }
        return title(for: issue, repair: repair, localizer: localizer)
    }

    static func title(
        for recovery: NewDownloadIssue.Recovery, componentsOutdated: Bool = false,
        repairsAutomatically: Bool = false, localizer: Localizer
    ) -> String? {
        switch recovery {
        case .login: localizer.t(L.Download.actionLogin)
        case .components:
            if componentsOutdated {
                localizer.t(L.Download.actionUpdateComponents)
            } else if repairsAutomatically {
                localizer.t(L.Download.actionRepairComponents)
            } else {
                localizer.t(L.Download.actionInstallComponents)
            }
        case .translationSettings: localizer.t(L.Download.actionTranslationSettings)
        case .localRecognition, .cloudRecognition: localizer.t(L.Download.actionOpenSettings)
        case .retry, .none: nil
        }
    }

    /// The call for a failed card. `entries` are the add queue's entries: every failed card
    /// waiting for the same sign-in, or for the same kind of component fix, is retried with
    /// it, with the one repair that covers them all (`DownloadComponentRepair.covering`).
    static func call(
        for issue: NewDownloadIssue,
        entryID: UUID,
        entries: [AddQueue.Entry],
        ffmpegMissing: () -> Bool
    ) -> Call {
        switch issue.recovery {
        case .login(let site, let url):
            let waiting = waitingEntryIDs(for: issue.recovery, entryID: entryID, entries: entries)
            return .login(site: site, url: url, retrying: waiting)
        case .components:
            let clicked = DownloadComponentRepair.repair(for: issue, ffmpegMissing: ffmpegMissing) ?? .homebrewSheet
            let waiting = waitingEntryIDs(for: issue.recovery, entryID: entryID, entries: entries)
            var sameKind: [UUID] = []
            var repairs: [DownloadComponentRepair] = []
            for id in waiting {
                let failure = id == entryID ? issue : entries.first { $0.id == id }?.failure
                guard let failure else { continue }
                let repair = DownloadComponentRepair.repair(for: failure, ffmpegMissing: ffmpegMissing) ?? .homebrewSheet
                guard repair.isAutomatic == clicked.isAutomatic else { continue }
                sameKind.append(id)
                repairs.append(repair)
            }
            guard clicked.isAutomatic else { return .componentSheet(retrying: sameKind) }
            return .repairComponents(DownloadComponentRepair.covering(repairs) ?? clicked, retrying: sameKind)
        case .translationSettings:
            return .translationSettings
        case .localRecognition(let queueID):
            return .localRecognition(queueID: queueID)
        case .cloudRecognition(let queueID):
            return .cloudRecognition(queueID: queueID)
        case .retry:
            return .retry(entryID)
        case .none:
            return .unavailable
        }
    }

    /// Double-clicking a failed card does the same as its first menu item; on a link
    /// nothing can help, it beeps.
    static func perform(_ issue: NewDownloadIssue, entryID: UUID, adds: AddQueue, model: ViewModel) {
        let retry: @MainActor ([UUID]) -> Void = { [weak adds] ids in adds?.retry(ids) }
        // Only asked for a failure that names no component and has no type: then no ffmpeg at
        // all (nothing can merge) means the sheet. Burning subtitles is typed and routed apart.
        let ffmpegMissing: () -> Bool = {
            // Component management off: the sheet is the only fix, so no need to look.
            guard adds.components != nil else { return true }
            return model.components.isMergingFFmpegMissing()
        }
        var call = call(for: issue, entryID: entryID, entries: adds.entries, ffmpegMissing: ffmpegMissing)
        if case .repairComponents(_, let ids) = call, adds.components == nil {
            // Component management is off: the sheet is the only fix left.
            call = .componentSheet(retrying: ids)
        }
        switch call {
        case .login(let site, let url, let ids):
            model.beginAddRecovery(.login(site: site, url: url), entryIDs: ids, retry: retry)
        case .repairComponents(let repair, let ids):
            Task { @MainActor [weak adds, weak model] in
                guard let adds else { return }
                if await !adds.repairComponents(ids, repair: repair) {
                    model?.enqueueNotice = CoreL10n.t(L.Components.repairDidNotHelp)
                }
            }
        case .componentSheet(let ids):
            model.beginAddRecovery(.components, entryIDs: ids, retry: retry)
        case .translationSettings:
            model.openSettings(paneID: "aiServices")
        case .localRecognition(let queueID):
            model.openLocalASRSettings(forQueuedTaskID: queueID)
        case .cloudRecognition(let queueID):
            model.openCloudASRSettings(forQueuedTaskID: queueID)
        case .retry(let id):
            adds.retry(id)
        case .unavailable:
            NSSound.beep()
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
