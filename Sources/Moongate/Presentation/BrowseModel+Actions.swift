import AppKit
import Foundation
import MoongateCore

// MARK: - Item actions

/// Everything the main window can do to videos. The context menus, the
/// Video menu and the tests all read `BrowseItemActions`, so they offer the
/// same things for the same videos.
enum BrowseItemCommand: Equatable {
    /// The one action that moves a video forward: start, pause, resume, sign
    /// in, update components, locate the file, play, download again…
    case primary(LibraryWorkspaceModel.ItemAction)
    /// The video has its own subtitle in the target language and its task asks
    /// which to use: that one…
    case useOwnSubtitles
    /// …or a translation with AI.
    case translateWithAI
    /// A video that was left part way: play it from the start instead.
    case playFromBeginning
    case retry
    case cancel
    /// A queued task that has not started yet.
    case changeOptions
    /// A finished video, processed again as a new version.
    case reprocess
    /// The video's own page (查看详情): its picture, Play and what it needs.
    /// A click on a home card plays (D1), so the page is opened from here.
    case showDetail
    case showInfo
    /// The system share menu for the video's file. The view draws it as a
    /// `ShareLink`; it makes no workspace call.
    case share
    case revealInFinder
    case copySourceLink
    case pin
    case unpin
    /// The one way to delete videos: asks first, moves their files to the
    /// Trash and removes their records; videos without files only lose
    /// their records. Cannot be undone from the app.
    case moveToTrash
    /// Export: a subtitle file, through the save panel.
    case exportSubtitleFile
    /// Export: a video with the subtitles burned in, made from the clean original.
    case exportBurnedVideo
    /// The burned video that is already there, in Finder.
    case showBurnedVideo
    /// Makes the burned video again from the current subtitles.
    case regenerateBurnedVideo
}

/// One command and the videos it acts on, in the order the library shows them.
struct BrowseItemEntry: Equatable {
    let command: BrowseItemCommand
    let targets: [UUID]
    var isEnabled = true
    /// Play goes on where the video was left, and says so.
    var resumesPlayback = false
}

/// What the main window offers for some videos, in three groups that menus
/// separate with dividers. One video gets everything that applies to it;
/// several get the commands that make sense together (retry, cancel,
/// Finder, pin, Trash), each acting on the videos it applies to.
struct BrowseItemActions: Equatable {
    /// What one video allows. Each answer is asked only when a command needs
    /// it, because some of them look at the disk.
    struct Facts {
        var primaryAction: (UUID) -> LibraryWorkspaceModel.ItemAction?
        /// A fix comes first, and plain Retry is still needed after it.
        var offersSecondaryRetry: (UUID) -> Bool
        var canCancel: (UUID) -> Bool
        var hasEditableQueuedOptions: (UUID) -> Bool
        var canReprocess: (UUID) -> Bool
        var hasFile: (UUID) -> Bool
        var hasSourceLink: (UUID) -> Bool
        var isPinned: (UUID) -> Bool
        /// Nothing works on the video any more, so it can be deleted.
        var canTrash: (UUID) -> Bool
        /// What one video can export; looks at the disk.
        var exportOptions: (UUID) -> ItemExportOptions? = { _ in nil }
        /// The built-in player remembers where the video was left.
        var hasSavedPosition: (UUID) -> Bool = { _ in false }
        /// The task asks whether to use the video's own subtitle or translate with AI.
        var asksSubtitleSource: (UUID) -> Bool = { _ in false }
        /// Its own page is in front in the main window, so 查看详情 has nowhere to go.
        var pageIsOpen: (UUID) -> Bool = { _ in false }
    }

    var task: [BrowseItemEntry] = []
    var file: [BrowseItemEntry] = []
    var removal: [BrowseItemEntry] = []
    /// One video's Export submenu; empty for several.
    var export: [BrowseItemEntry] = []

    var all: [BrowseItemEntry] { task + file + removal + export }

    /// The Export entries for one video. Each is shown and is enabled only
    /// when that export can be made now. With a burned video already there,
    /// showing it comes first and making it again second.
    static func exportEntries(_ id: UUID, options: ItemExportOptions?) -> [BrowseItemEntry] {
        guard let options else { return [] }
        var entries = [
            BrowseItemEntry(command: .exportSubtitleFile, targets: [id], isEnabled: options.canExportSubtitleFile),
        ]
        if options.burnedVideo != nil {
            entries.append(BrowseItemEntry(command: .showBurnedVideo, targets: [id]))
            entries.append(BrowseItemEntry(command: .regenerateBurnedVideo, targets: [id], isEnabled: options.canBurn))
        } else {
            entries.append(BrowseItemEntry(command: .exportBurnedVideo, targets: [id], isEnabled: options.canBurn))
        }
        return entries
    }

    /// The entry for a command, if it is offered.
    func entry(_ command: BrowseItemCommand) -> BrowseItemEntry? {
        all.first { $0.command == command }
    }

    /// The entry of the card's one action, if it is not one of the fixed
    /// commands.
    var primary: BrowseItemEntry? {
        task.first { if case .primary = $0.command { return true } else { return false } }
    }

    /// `ids` in the order the library shows them; videos that are gone are
    /// left out by the caller.
    static func evaluate(_ ids: [UUID], facts: Facts) -> BrowseItemActions {
        switch ids.count {
        case 0: return BrowseItemActions()
        case 1: return single(ids[0], facts: facts)
        default: return several(ids, facts: facts)
        }
    }

    private static func single(_ id: UUID, facts: Facts) -> BrowseItemActions {
        var result = BrowseItemActions()
        // The question the task waits on (or will ask) comes first: answering it is
        // what moves the video on.
        if facts.asksSubtitleSource(id) {
            result.task.append(BrowseItemEntry(command: .useOwnSubtitles, targets: [id]))
            result.task.append(BrowseItemEntry(command: .translateWithAI, targets: [id]))
        }
        let primary = facts.primaryAction(id)
        // Retry is one command whether it is the main action or follows a fix.
        if primary == .retry || facts.offersSecondaryRetry(id) {
            if let primary, primary != .retry {
                result.task.append(BrowseItemEntry(command: .primary(primary), targets: [id]))
            }
            result.task.append(BrowseItemEntry(command: .retry, targets: [id]))
        } else if let primary {
            result.task.append(BrowseItemEntry(command: .primary(primary), targets: [id]))
        }
        // Play goes on where the video was left; the beginning is one item below.
        if primary == .play, facts.hasSavedPosition(id), let index = result.task.firstIndex(where: {
            $0.command == .primary(.play)
        }) {
            result.task[index].resumesPlayback = true
            result.task.insert(BrowseItemEntry(command: .playFromBeginning, targets: [id]), at: index + 1)
        }
        if facts.canCancel(id) {
            result.task.append(BrowseItemEntry(command: .cancel, targets: [id]))
        }
        if facts.hasEditableQueuedOptions(id) {
            result.task.append(BrowseItemEntry(command: .changeOptions, targets: [id]))
        } else if facts.canReprocess(id) {
            result.task.append(BrowseItemEntry(command: .reprocess, targets: [id]))
        }

        // Its own page first, then as in Finder: Show Info, Pin, Share…, Copy
        // Link, Show in Finder, and the Export submenu at the end of the group.
        let hasFile = facts.hasFile(id)
        if !facts.pageIsOpen(id) {
            result.file.append(BrowseItemEntry(command: .showDetail, targets: [id]))
        }
        result.file.append(BrowseItemEntry(command: .showInfo, targets: [id]))
        result.file.append(BrowseItemEntry(command: facts.isPinned(id) ? .unpin : .pin, targets: [id]))
        if hasFile {
            result.file.append(BrowseItemEntry(command: .share, targets: [id]))
        }
        if facts.hasSourceLink(id) {
            result.file.append(BrowseItemEntry(command: .copySourceLink, targets: [id]))
        }
        // Not twice when it is already the video's one action.
        if primary != .revealInFinder {
            result.file.append(BrowseItemEntry(command: .revealInFinder, targets: [id], isEnabled: hasFile))
        }

        // The Video menu keeps Move to Trash in place and disabled while a task
        // runs; the context menu leaves out what cannot be used.
        result.removal.append(BrowseItemEntry(command: .moveToTrash, targets: [id], isEnabled: facts.canTrash(id)))
        result.export = exportEntries(id, options: facts.exportOptions(id))
        return result
    }

    private static func several(_ ids: [UUID], facts: Facts) -> BrowseItemActions {
        var result = BrowseItemActions()
        let retrying = ids.filter { facts.primaryAction($0) == .retry || facts.offersSecondaryRetry($0) }
        if !retrying.isEmpty {
            result.task.append(BrowseItemEntry(command: .retry, targets: retrying))
        }
        let cancelling = ids.filter(facts.canCancel)
        if !cancelling.isEmpty {
            result.task.append(BrowseItemEntry(command: .cancel, targets: cancelling))
        }

        let unpinned = ids.filter { !facts.isPinned($0) }
        if !unpinned.isEmpty {
            result.file.append(BrowseItemEntry(command: .pin, targets: unpinned))
        }
        let pinned = ids.filter(facts.isPinned)
        if !pinned.isEmpty {
            result.file.append(BrowseItemEntry(command: .unpin, targets: pinned))
        }
        // Which files exist is read when Finder is asked, not for the menu.
        result.file.append(
            BrowseItemEntry(command: .revealInFinder, targets: ids, isEnabled: ids.contains(where: facts.hasFile))
        )

        let trashable = ids.filter(facts.canTrash)
        result.removal.append(BrowseItemEntry(command: .moveToTrash, targets: trashable, isEnabled: !trashable.isEmpty))
        return result
    }
}

/// The workspace call a command makes. Kept apart from making it, so the
/// tests can check every route without a library on disk.
enum BrowseItemCall: Equatable {
    case perform(LibraryWorkspaceModel.ItemAction, UUID)
    /// Answers the task's subtitle question.
    case chooseSubtitle(PlatformTargetSubtitleUse, UUID)
    /// The player window, which plays what it can.
    case open(UUID)
    /// The player window, playing from the start.
    case openFromBeginning(UUID)
    case cancelTask(UUID)
    case showQueuedOptions(UUID)
    case showReprocessOptions(UUID)
    /// The video's own page.
    case showDetail(UUID)
    case showInformation(UUID)
    /// One video: explains itself when its file has gone.
    case revealInFinder(UUID)
    /// Several videos: Finder selects the files that exist.
    case revealFiles([UUID])
    case copySourceLink(UUID)
    case setPinned(Bool, [UUID])
    /// The window asks before anything goes to the Trash.
    case confirmTrash([UUID])
    case exportSubtitleFile(UUID)
    case exportBurnedVideo(UUID)
    case revealBurnedVideo(UUID)
}

extension BrowseItemEntry {
    var calls: [BrowseItemCall] {
        guard isEnabled, !targets.isEmpty else { return [] }
        switch command {
        case .primary(let action):
            return targets.map { action == .play ? .open($0) : .perform(action, $0) }
        case .useOwnSubtitles:
            return targets.prefix(1).map { .chooseSubtitle(.platform, $0) }
        case .translateWithAI:
            return targets.prefix(1).map { .chooseSubtitle(.ai, $0) }
        case .playFromBeginning:
            return targets.prefix(1).map { .openFromBeginning($0) }
        case .retry:
            return targets.map { .perform(.retry, $0) }
        case .cancel:
            return targets.map { .cancelTask($0) }
        case .changeOptions:
            return targets.prefix(1).map { .showQueuedOptions($0) }
        case .reprocess:
            return targets.prefix(1).map { .showReprocessOptions($0) }
        case .showDetail:
            return targets.prefix(1).map { .showDetail($0) }
        case .showInfo:
            return targets.prefix(1).map { .showInformation($0) }
        case .share:
            return []
        case .revealInFinder:
            if targets.count == 1, let only = targets.first { return [.revealInFinder(only)] }
            return [.revealFiles(targets)]
        case .copySourceLink:
            return targets.prefix(1).map { .copySourceLink($0) }
        case .pin:
            return [.setPinned(true, targets)]
        case .unpin:
            return [.setPinned(false, targets)]
        case .moveToTrash:
            return [.confirmTrash(targets)]
        case .exportSubtitleFile:
            return targets.prefix(1).map { .exportSubtitleFile($0) }
        case .exportBurnedVideo, .regenerateBurnedVideo:
            return targets.prefix(1).map { .exportBurnedVideo($0) }
        case .showBurnedVideo:
            return targets.prefix(1).map { .revealBurnedVideo($0) }
        }
    }
}

@MainActor
extension BrowseItemCommand {
    func title(localizer: Localizer) -> String {
        switch self {
        case .primary(let action): return LibraryDisplay.actionTitle(action, localizer: localizer)
        case .useOwnSubtitles: return localizer.t(L.PlatformSubtitles.useOwnCommand)
        case .translateWithAI: return localizer.t(L.PlatformSubtitles.useAI)
        case .playFromBeginning: return localizer.t(L.Library.playFromBeginning)
        case .retry: return localizer.t(L.Common.retry)
        case .cancel: return localizer.t(L.Library.cancelDownload)
        case .changeOptions: return localizer.t(L.Library.changeOptions)
        case .reprocess: return localizer.t(L.Library.reprocess)
        case .showDetail: return localizer.t(L.Library.viewDetails)
        case .showInfo: return localizer.t(L.Library.viewInfo)
        case .share: return localizer.t(L.Library.shareEllipsis)
        case .revealInFinder: return localizer.t(L.Library.revealInFinder)
        case .copySourceLink: return localizer.t(L.Library.copySourceLink)
        case .pin: return localizer.t(L.Library.pin)
        case .unpin: return localizer.t(L.Library.unpin)
        case .moveToTrash: return localizer.t(L.Library.moveToTrashEllipsis)
        case .exportSubtitleFile: return localizer.t(L.Export.subtitleFile)
        case .exportBurnedVideo: return localizer.t(L.Export.burnedVideo)
        case .showBurnedVideo: return localizer.t(L.Export.showBurnedVideo)
        case .regenerateBurnedVideo: return localizer.t(L.Export.regenerateBurnedVideo)
        }
    }
}

@MainActor
extension LibraryWorkspaceModel {
    /// The facts `BrowseItemActions` asks about, read from the library and
    /// the running tasks.
    var browseItemFacts: BrowseItemActions.Facts {
        BrowseItemActions.Facts(
            primaryAction: { [unowned self] in primaryAction(for: $0) },
            offersSecondaryRetry: { [unowned self] in offersSecondaryRetry(for: $0) },
            canCancel: { [unowned self] in canCancelTask(for: $0) },
            // Only a queued item with a live task behind it can still change options.
            hasEditableQueuedOptions: { [unowned self] in
                processing(for: $0)?.state.isQueued == true && !isOrphanedQueuedRecord($0)
            },
            canReprocess: { [unowned self] id in
                guard processing(for: id)?.state.isActive != true else { return false }
                return item(for: id)?.latestVersion?.artifacts.contains {
                    $0.role == .video || $0.role == .renderedVideo
                } == true
            },
            hasFile: { [unowned self] in fileStatus(for: $0).revealURL != nil },
            hasSourceLink: { [unowned self] in copyableSourceLink(itemID: $0) != nil },
            isPinned: { [unowned self] in item(for: $0)?.isPinned == true },
            // Files a task or an export still uses cannot go to the Trash.
            // Whether files exist is checked once, when the confirmation
            // opens, never while the menu redraws.
            canTrash: { [unowned self] in canMoveToTrash(itemID: $0) },
            exportOptions: { [unowned self] in exportOptions(for: $0) },
            asksSubtitleSource: { [unowned self] in platformSubtitleQuestion(for: $0) != nil }
        )
    }
}

extension BrowseModel {
    /// The actions for the clicked or selected videos. Links still being
    /// added and videos that are gone are left out.
    func itemActions(for ids: Set<UUID>) -> BrowseItemActions {
        let targets = BrowseCommandAvailability.targets(selection: ids, openItemID: nil, order: commandOrder)
            .filter { workspace.item(for: $0) != nil }
        return BrowseItemActions.evaluate(targets, facts: itemFacts)
    }

    /// The workspace's facts, what the player remembers, and the main window's page.
    var itemFacts: BrowseItemActions.Facts {
        var facts = workspace.browseItemFacts
        let positions = playbackPositions
        // Only when opening it would really go back there (继续播放).
        facts.hasSavedPosition = { positions.resumes($0) }
        let open = navigation.openItemID
        facts.pageIsOpen = { $0 == open }
        return facts
    }

    /// Carries out a command. Moving to the Trash is handed back to the
    /// window, which asks first. `upNext`: the row a video was chosen in, for
    /// the player's Up Next (a home card's shelf); nil takes the library's order.
    /// `player`: the command came from the player window. Show Info opens its
    /// inspector there, and what only the main window shows brings that
    /// window forward first.
    func run(
        _ entry: BrowseItemEntry, confirmTrash: ([UUID]) -> Void, upNext: (UUID) -> [UUID]? = { _ in nil },
        player: PlayerWindowModel? = nil
    ) {
        let calls = entry.calls
        if let player, calls.contains(where: \.presentsInMainWindow) { player.showMainWindow() }
        for call in calls {
            switch call {
            case .perform(let action, let id): perform(action, on: id)
            case .chooseSubtitle(let use, let id): workspace.choosePlatformSubtitle(use, itemID: id)
            case .open(let id): open(id, upNext: upNext(id))
            case .openFromBeginning(let id): open(id, fromBeginning: true, upNext: upNext(id))
            case .cancelTask(let id): workspace.cancelTask(for: id)
            case .showQueuedOptions(let id): workspace.showQueuedOptions(for: id)
            case .showReprocessOptions(let id): workspace.showReprocessOptions(for: id)
            case .showDetail(let id): showDetail(id, upNext: upNext(id))
            case .showInformation(let id):
                if let player, player.itemID == id {
                    player.showInformation()
                } else {
                    workspace.showInformation(for: id)
                }
            case .revealInFinder(let id): workspace.revealInFinder(itemID: id)
            case .revealFiles(let ids):
                let urls = ids.compactMap(fileURL(for:))
                guard !urls.isEmpty else { NSSound.beep(); continue }
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            case .copySourceLink(let id): workspace.copySourceLink(itemID: id)
            case .setPinned(let pinned, let ids): setPinned(pinned, on: Set(ids))
            case .confirmTrash(let ids): confirmTrash(ids)
            case .exportSubtitleFile(let id): workspace.exportSubtitleFile(itemID: id)
            case .exportBurnedVideo(let id): workspace.exportBurnedVideo(itemID: id)
            case .revealBurnedVideo(let id): workspace.revealBurnedVideo(itemID: id)
            }
        }
    }
}
