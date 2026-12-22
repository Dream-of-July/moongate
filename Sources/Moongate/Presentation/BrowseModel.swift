import Combine
import Foundation
import MoongateCore
import Observation
import SwiftUI

/// One video as the grid and the list draw it.
struct ItemCard: Identifiable, Equatable {
    let id: UUID
    let title: String
    let coverURL: URL?
    let status: LibraryStatusLine
    /// Set while a task runs; nil inside means the amount is unknown.
    let activity: Activity?
    let failure: Failure?
    let isPinned: Bool
    let site: String
    let addedAt: Date
    /// The downloaded video, whether or not it is still there; a cover is
    /// taken from it when there is no picture.
    var videoFileURL: URL? = nil
    /// One line a finished video still has to say (its on-screen text was not
    /// translated, or only text was sent). Shown in place of site and date.
    var note: String? = nil
    /// Where the video was left in the built-in player, if it is remembered.
    var watched: PlaybackPosition? = nil
    /// The whole link of a link still being added, for its tooltip; its title is
    /// the short form.
    var link: String? = nil
    /// A link that could not be read: the downloader's own words behind the
    /// card's sentence, for its tooltip only.
    var linkDetail: String? = nil
    /// Live task state for the toolbar; independent of which rows are visible.
    var toolbarTask: ToolbarTaskBadge.Lane? = nil

    /// The watched line under the cover: not while a task's bar is there.
    var showsWatchedProgress: Bool { activity == nil && (watched?.fraction ?? 0) > 0 }

    /// A link card's tooltip: the whole link, then what the downloader said.
    /// Empty for a video.
    var linkHelp: String {
        guard let link else { return "" }
        guard let linkDetail, !linkDetail.isEmpty else { return link }
        return link + "\n" + linkDetail
    }

    struct Activity: Equatable {
        /// The last known amount; shownProgress omits it while indeterminate.
        let progress: Double?
        let isPaused: Bool
        /// Speed and remaining time, or empty. The task popover shows it.
        let detail: String
        /// Working, but how far is unknown right now (see
        /// `LiveQueueDetails.isProgressIndeterminate`).
        var isIndeterminate = false
        /// The step and the time left, for the line under a cover and the list's
        /// status column (`LibraryDisplay.compactDetail`). Empty: the status says it.
        var compactDetail = ""
        /// A post-processing export may still be waiting to obtain its slot.
        var isWaitingForSlot = false

        /// What a bar shows: nil animates it.
        var shownProgress: Double? { isIndeterminate ? nil : progress }
    }
}

/// Where Video > Quick Look reaches the preview of the grid or the list.
@MainActor
final class QuickLookCommand {
    /// Set by the view that is shown.
    var toggle: (() -> Void)?
}

enum BrowseLayout: String, CaseIterable {
    case grid
    case list
}

enum BrowseOrder: String, CaseIterable {
    /// Pinned and running items first, then the most recently changed.
    case recent
    case added
    case title

    /// Pinned videos come first in every order, so a pin means the same
    /// thing whichever order is chosen. `reversed` turns each part around
    /// from the order's natural direction (newest first, A to Z).
    func sorted(_ cards: [ItemCard], reversed: Bool = false) -> [ItemCard] {
        let ordered: [ItemCard]
        switch self {
        case .recent:
            // The library already put these in order, pinned first.
            ordered = cards
        case .added:
            ordered = cards.sorted { $0.addedAt > $1.addedAt }
        case .title:
            ordered = cards.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        let pinned = ordered.filter(\.isPinned)
        let rest = ordered.filter { !$0.isPinned }
        return reversed ? pinned.reversed() + rest.reversed() : pinned + rest
    }

    /// Whether the natural direction is ascending, as the Sort By menu's
    /// 升序 / 降序 items name it: titles go A to Z, dates newest first.
    var isNaturallyAscending: Bool { self == .title }

    func isAscending(reversed: Bool) -> Bool { isNaturallyAscending != reversed }

    /// The `reversed` flag that shows this order in `ascending` direction.
    func reversed(forAscending ascending: Bool) -> Bool { ascending != isNaturallyAscending }
}

/// Everything the main window's views may know about the library and its
/// tasks, and everything they may ask for.
///
/// It wraps the existing workspace model and queue for now. Moving the
/// pipeline later changes this file, not the views.
///
/// `ObservableObject` is only here so that a `StateObject` can create it once;
/// views observe the properties themselves.
@MainActor
@Observable
final class BrowseModel: ObservableObject {
    private(set) var cards: [ItemCard] = []
    /// Running tasks and those that need the person, whatever the filter shows.
    private(set) var activity: [ItemCard] = []
    /// Of those, the ones a task works on or waits for, and the ones that need
    /// the person: the home page's Processing row and its attention bar.
    private(set) var workingIDs: Set<UUID> = []
    private(set) var attentionIDs: Set<UUID> = []

    var selection: Set<UUID> = [] {
        didSet {
            guard selection != oldValue else { return }
            shareSelection()
        }
    }
    /// The page pushed over the library: a video's page. Videos play in the
    /// player window (`playerWindow`).
    var navigation = BrowseNavigation() {
        didSet {
            guard navigation.path != oldValue.path || navigation.detailItemID != oldValue.detailItemID else { return }
            workspace.page = navigation.page
            dropHiddenSelection()
            shareSelection()
        }
    }
    /// The navigation stack's path; emptied, it is back in the library.
    var path: [BrowseRoute] { navigation.path }
    var readyHomeKeyboardReturn: HomeKeyboardReturnReceipt? { navigation.readyHomeKeyboardReturn }

    func updateNavigationStack(_ path: [BrowseRoute]) { navigation.updateStackPath(path) }
    func closeBrowsePage() { navigation.close() }
    func invalidateHomeKeyboardReturn() { navigation.invalidateHomeKeyboardReturn() }

    func takeHomeKeyboardReturn(
        id: UUID, renderedTarget: HomeFocusTarget?, currentHome: HomeFocusMap?
    ) -> HomeFocusTarget? {
        navigation.takeHomeKeyboardReturn(id: id, renderedTarget: renderedTarget, currentHome: currentHome)
    }
    /// The row or list the open video's page came from, in its order: what
    /// the player's Up Next card picks from when the video is played there.
    private(set) var upNextOrder: [UUID] = []
    /// Kept after going back, so a page does not go blank while it leaves.
    var detailItemID: UUID? { navigation.detailItemID }
    /// The video in the player window; nil while it is closed.
    var playerItemID: UUID? { playerWindow.itemID }
    /// The video of the page in front; nil in the library.
    var openItemID: UUID? { navigation.openItemID }
    var page: BrowsePage { navigation.page }
    var layout: BrowseLayout {
        didSet { defaults.set(layout.rawValue, forKey: Self.layoutKey) }
    }
    var order: BrowseOrder {
        didSet {
            defaults.set(order.rawValue, forKey: Self.orderKey)
            // Another order starts in its own natural direction, as in Finder.
            if order != oldValue { orderReversed = false }
            refresh()
        }
    }
    /// Whether the order runs against its natural direction. Kept apart from
    /// `browse.order`, whose stored values stay as they were.
    var orderReversed: Bool {
        didSet {
            guard orderReversed != oldValue else { return }
            defaults.set(orderReversed, forKey: Self.orderReversedKey)
            refresh()
        }
    }

    /// The Sort By menu's 升序 / 降序.
    var orderIsAscending: Bool {
        get { order.isAscending(reversed: orderReversed) }
        set { orderReversed = order.reversed(forAscending: newValue) }
    }

    @ObservationIgnored let workspace: LibraryWorkspaceModel
    /// Video > Quick Look: the grid or the list, whichever is shown, opens
    /// its own preview, as Space does there.
    @ObservationIgnored let quickLook = QuickLookCommand()
    /// Where each video was left in the built-in player.
    @ObservationIgnored let playbackPositions: PlaybackPositionStore
    /// The one window every video plays in.
    @ObservationIgnored let playerWindow: PlayerWindowModel
    @ObservationIgnored private let localizer: Localizer
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private var refreshIsScheduled = false

    private static let layoutKey = "browse.layout"
    private static let orderKey = "browse.order"
    private static let orderReversedKey = "browse.orderReversed"

    init(
        workspace: LibraryWorkspaceModel,
        localizer: Localizer,
        defaults: UserDefaults = .standard,
        playbackPositions: PlaybackPositionStore? = nil,
        playerWindow: PlayerWindowModel? = nil
    ) {
        self.workspace = workspace
        // A model given its own defaults (a test's suite) keeps its own positions
        // and its own player window.
        self.playbackPositions = playbackPositions
            ?? (defaults === UserDefaults.standard ? .shared : PlaybackPositionStore(defaults: defaults))
        self.playerWindow = playerWindow
            ?? (defaults === UserDefaults.standard ? .shared : PlayerWindowModel(defaults: defaults, showMainWindow: {}))
        self.localizer = localizer
        self.defaults = defaults
        layout = defaults.string(forKey: Self.layoutKey).flatMap(BrowseLayout.init) ?? .grid
        order = defaults.string(forKey: Self.orderKey).flatMap(BrowseOrder.init) ?? .recent
        orderReversed = defaults.bool(forKey: Self.orderReversedKey)

        // A position is published when it is committed, not while a video plays.
        workspace.objectWillChange
            .merge(with: localizer.objectWillChange, self.playbackPositions.objectWillChange)
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &subscriptions)
        workspace.$selectedItemID
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id in self?.adoptSelection(id) }
            .store(in: &subscriptions)
        refresh()
        if let selected = workspace.selectedItemID { selection = [selected] }
        self.playerWindow.attach(self)
    }

    // MARK: Cards

    /// Changes arrive in bursts and before they take effect, so they are read
    /// once on the next turn.
    private func scheduleRefresh() {
        guard !refreshIsScheduled else { return }
        refreshIsScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshIsScheduled = false
            self?.refresh()
        }
    }

    private func refresh() {
        let visible = order.sorted(workspace.projectedItems.map { card(for: $0) }, reversed: orderReversed)
        if visible != cards { cards = visible }

        let working = LibraryProjection
            .items(in: workspace.envelope, filter: .active, liveProcessing: workspace.liveProcessing)
        let waiting = LibraryProjection
            .items(in: workspace.envelope, filter: .needsAttention, liveProcessing: workspace.liveProcessing)
        var entries = (working + waiting).map { card(for: $0) }
        // A burned video made afterwards runs outside the queue's records.
        let exporting = Set(workspace.exportJobs.map(\.libraryItemID)).subtracting(entries.map(\.id))
        if !exporting.isEmpty {
            let exports = LibraryProjection
                .items(in: workspace.envelope, filter: .all, liveProcessing: workspace.liveProcessing)
                .filter { exporting.contains($0.id) }
            entries = exports.map { card(for: $0) } + entries
        }
        if entries != activity { activity = entries }
        let attention = Set(waiting.map(\.id))
        // A task left queued when the app quit waits for nothing: its way on
        // is Download Again, so Home does not keep it in Processing.
        let busy = Set(working.map(\.id).filter { !workspace.isOrphanedQueuedRecord($0) })
            .union(exporting).subtracting(attention)
        if busy != workingIDs { workingIDs = busy }
        if attention != attentionIDs { attentionIDs = attention }

        // Items that are gone cannot stay selected or open.
        let known = Set(workspace.envelope.items.map(\.id))
        navigation.closePages(keeping: known.contains)
        if workspace.isLoaded, let playing = playerWindow.itemID, !known.contains(playing) { playerWindow.close() }
        dropHiddenSelection()
    }

    /// Commands act on the selection, so it never holds a video that the grid
    /// does not show. The open video is the exception until its page closes.
    private func dropHiddenSelection() {
        guard openItemID == nil else { return }
        let visible = selection.intersection(cards.map(\.id))
        if visible != selection { selection = visible }
    }

    private func card(for projected: LibraryProjectedItem) -> ItemCard {
        let item = projected.item
        return Self.card(
            for: item,
            processing: projected.processing,
            details: workspace.queueDetails(for: item.id),
            exporting: Self.exportingActivity(for: item.id, in: workspace, localizer: localizer),
            action: workspace.primaryAction(for: item.id),
            videoFileURL: Self.coverVideoURL(for: item, in: workspace),
            watched: playbackPositions.position(for: item.id),
            localizer: localizer
        )
    }

    /// A video with burned subtitles being made afterwards, as its card and the
    /// inspector show it.
    static func exportingActivity(
        for itemID: UUID, in workspace: LibraryWorkspaceModel, localizer: Localizer
    ) -> ItemCard.Activity? {
        workspace.exportJob(for: itemID).map { job in
            let detail = localizer.t(job.isWaitingForSlot ? L.Export.waitingForSlot : L.Export.burning)
            return ItemCard.Activity(
                progress: job.progress, isPaused: false, detail: detail, compactDetail: detail,
                isWaitingForSlot: job.isWaitingForSlot
            )
        }
    }

    /// One video as the grid shows it, from what the library and the queue know.
    static func card(
        for item: MoongateCore.LibraryItem,
        processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?,
        exporting: ItemCard.Activity? = nil,
        action: LibraryWorkspaceModel.ItemAction? = nil,
        videoFileURL: URL? = nil,
        watched: PlaybackPosition? = nil,
        localizer: Localizer
    ) -> ItemCard {
        var status = LibraryDisplay.status(processing, details: details, localizer: localizer)
        var activity: ItemCard.Activity?
        let hasProgressLane = LibraryDisplay.showsProgress(processing)
        var exportLane: ToolbarTaskBadge.Lane?
        if let processing, hasProgressLane {
            let isPaused = details?.isPaused == true
            activity = ItemCard.Activity(
                progress: processing.progress,
                isPaused: isPaused,
                detail: isPaused ? "" : LibraryDisplay.liveDetail(details, localizer: localizer),
                isIndeterminate: !isPaused && details?.isProgressIndeterminate == true,
                compactDetail: LibraryDisplay.compactDetail(status, details: details, localizer: localizer)
            )
        } else if let exporting {
            activity = exporting
            exportLane = .export(
                isWaitingForSlot: exporting.isWaitingForSlot, shownProgress: exporting.shownProgress
            )
            // Making a video with burned subtitles: not "Completed" while it runs.
            status = LibraryStatusLine(text: exporting.compactDetail, symbol: "captions.bubble", tone: .active)
        }
        let failure = Failure.kind(
            state: processing?.state,
            attention: processing?.attention?.resolvedKind,
            linkFailure: details?.failureKind,
            // Without a live task (after a restart) the cause the record kept decides.
            failure: details?.classifiedFailure?.kind ?? processing?.attention?.currentFailure?.kind
        ).map { kind in
            Failure(
                kind: kind,
                message: LibraryDisplay.problemDetail(processing, details: details, localizer: localizer)
                    ?? LibraryDisplay.stageLabel(processing, localizer: localizer),
                action: action
            )
        }
        return ItemCard(
            id: item.id,
            title: item.title,
            coverURL: item.thumbnail.flatMap { URL(string: $0.urlString) },
            status: status,
            activity: activity,
            failure: failure,
            isPinned: item.isPinned,
            site: LibraryDisplay.sourceSite(item) ?? "",
            addedAt: item.createdAt,
            videoFileURL: videoFileURL,
            note: LibraryDisplay.finishedNote(
                processing, details: details, version: item.latestVersion, localizer: localizer
            ),
            watched: watched,
            toolbarTask: exportLane ?? .library(
                isLive: details != nil, isQueued: processing?.state == .queued,
                hasProgressLane: hasProgressLane, isPaused: details?.isPaused == true,
                isWaitingForSlot: details?.isWaitingForSlot == true || details?.isWaitingForStageSlot == true
                    || details?.isWaitingForJoinedConversionSlot == true,
                isWaitingForResumeSlot: details?.isWaitingForResumeSlot == true, shownProgress: activity?.shownProgress
            )
        )
    }

    // MARK: Selection

    /// The item the main window's inspector, Share and commands are about.
    var focusedItemID: UUID? {
        openItemID ?? (selection.count == 1 ? selection.first : nil)
    }

    private func shareSelection() {
        if workspace.selectedItemID != focusedItemID {
            workspace.selectedItemID = focusedItemID
        }
    }

    /// The workspace also selects: from a notification, an undo, a new task.
    private func adoptSelection(_ id: UUID?) {
        guard id == workspace.selectedItemID, id != focusedItemID else { return }
        guard let id else {
            // Hidden by a filter or removed. Several selected items are no
            // single selection, so there is nothing to clear then.
            if let open = openItemID {
                // A filter hid the open video, for example when it finished.
                // Its page stays.
                workspace.selectedItemID = open
            } else if selection.count == 1 {
                selection = []
            }
            return
        }
        switch Self.adoption(
            showsHome: Self.showsHome(
                destination: workspace.sidebarDestination, searchText: workspace.searchText, homeEnabled: HomeSwitch.isOn(in: defaults)
            ),
            pageIsOpen: !path.isEmpty
        ) {
        case .select:
            closeBrowsePage()
            selection = [id]
        case .closePage:
            // The page would otherwise stay on its video while the window's
            // selection, and the information beside it, name another.
            closeBrowsePage()
            selection = []
        case .ignore:
            // Left in place, File > Share would act on this video while the
            // ring and the Video menu stay on the focused one.
            workspace.selectedItemID = focusedItemID
        }
    }

    enum Adoption: Equatable {
        /// Closes any page and selects the video.
        case select
        /// Closes the page over the home page and selects nothing.
        case closePage
        /// The home page is in front: it keeps what it has.
        case ignore
    }

    /// What a video the workspace selects does to the window. The home page
    /// selects only the card with its keyboard (`BrowseShell.selectOnHome`):
    /// a video selected elsewhere (an import, a restored selection, an options
    /// sheet) would be a selection no ring shows, which the Video menu still
    /// acts on. A page over it closes, as it does everywhere else.
    static func adoption(showsHome: Bool, pageIsOpen: Bool) -> Adoption {
        guard showsHome else { return .select }
        return pageIsOpen ? .closePage : .ignore
    }

    /// The home page is in front of the library: chosen in the sidebar and no
    /// search typed (a search shows its results as the grid).
    static func showsHome(destination: LibraryWorkspaceModel.SidebarDestination, searchText: String, homeEnabled: Bool) -> Bool {
        homeEnabled && destination == .home && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Commands

    func perform(_ action: LibraryWorkspaceModel.ItemAction, on id: UUID) {
        if action == .play {
            open(id)
        } else {
            workspace.perform(action, itemID: id)
        }
    }

    /// A video's own page: its picture, Play and what it needs. A click on a
    /// card plays (12-16 D1), so the item menus' 查看详情 opens it. `upNext`:
    /// the row it was opened from; otherwise the library's order as filtered now.
    func showDetail(_ id: UUID, upNext: [UUID]? = nil, keyboardHomeTarget: HomeFocusTarget? = nil) {
        upNextOrder = upNext ?? cards.map(\.id)
        navigation.showDetail(id, keyboardHomeTarget: keyboardHomeTarget)
        // Going back finds it selected.
        selection = [id]
        shareSelection()
    }

    /// Plays the video in the player window, opening it or replacing what it
    /// shows; the main window stays on its page. It starts where it was left,
    /// or from the beginning. `upNext`: the row it was played from. Played
    /// from the library, the library's order as filtered now; from a video's
    /// page, the row that page came from; the video already in the player
    /// keeps its own row.
    /// A click on a card, a double-click or Return in the library: a video
    /// that plays here plays (D1); one with a task on it, a problem or a
    /// cancelled run opens its page, where the one thing to do is. The rule
    /// Home's cards follow, for every way into a video: a run cancelled
    /// during its conversion keeps the original it downloaded, which played
    /// as a frozen picture with only its sound.
    func activate(_ id: UUID, upNext: [UUID]? = nil, keyboardHomeTarget: HomeFocusTarget? = nil) {
        if HomeCardClick.playsAtOnce(
            primary: workspace.primaryAction(for: id),
            playback: workspace.fileStatus(for: id).embeddedPlayback
        ) {
            open(id, upNext: upNext)
        } else {
            showDetail(id, upNext: upNext, keyboardHomeTarget: keyboardHomeTarget)
        }
    }

    func open(_ id: UUID, fromBeginning: Bool = false, upNext: [UUID]? = nil) {
        workspace.cancelSubtitlePlayback()
        // Forgotten first, so the player does not go back to it even when it
        // cannot play here.
        if fromBeginning { playbackPositions.remove(id) }
        showForPlayback(id, upNext: upNext, videoURL: workspace.fileStatus(for: id).videoURL)
        play(id, fromBeginning: fromBeginning)
    }

    func openSubtitleMatch(_ match: SubtitleSearchMatch) {
        guard playerWindow.browse === self else { return }
        guard workspace.canOpenSubtitleMatch(match) else { return }
        let files = workspace.fileStatus(for: match.itemID)
        guard files.videoExists, let url = files.videoURL, url.isFileURL else { return }
        showForPlayback(match.itemID, upNext: nil, videoURL: url)
        workspace.requestSubtitlePlayback(match)
    }

    private func showForPlayback(_ id: UUID, upNext: [UUID]?, videoURL: URL?) {
        let row: [UUID]
        if let upNext {
            row = upNext
        } else if Self.keepsUpNextOrder(page: page, openItemID: navigation.openItemID, opening: id) {
            row = upNextOrder
        } else if Self.keepsUpNextOrder(page: .player, openItemID: playerWindow.itemID, opening: id) {
            row = playerWindow.upNextOrder
        } else {
            row = cards.map(\.id)
        }
        playerWindow.show(id, upNext: row, videoURL: videoURL)
    }

    /// Played from the page of the video already open (its page's Play, the
    /// player's own Play): the row that page came from still holds. Anything
    /// else (the library, the activity popover over another video) takes the
    /// library's order, so an old row is never offered.
    static func keepsUpNextOrder(page: BrowsePage, openItemID: UUID?, opening id: UUID) -> Bool {
        page != .library && openItemID == id
    }

    /// The video the player's Up Next card offers after the one it shows.
    var upNextItemID: UUID? {
        playerWindow.upNextItemID { [workspace] id in workspace.primaryAction(for: id) == .play }
    }

    /// The player's Up Next card: the next video plays in the same window.
    /// The main window and its selection stay as they are.
    func playNext(_ id: UUID) {
        playerWindow.showNext(id)
        play(id, fromBeginning: false)
    }

    /// The play request the player window takes once it shows the video.
    private func play(_ id: UUID, fromBeginning: Bool) {
        let files = workspace.fileStatus(for: id)
        switch files.embeddedPlayback {
        case .supported, .softwareDecodable, .checking:
            if files.videoExists { workspace.play(itemID: id, explainsInPlace: true, fromBeginning: fromBeginning) }
        case .undecodable, .unavailable:
            // The window says why and offers what helps.
            break
        }
    }

    func setPinned(_ pinned: Bool, on ids: Set<UUID>) {
        for id in ids { workspace.setPinned(pinned, itemID: id) }
    }

    /// Files that exist, for dragging out, Quick Look and Finder.
    func fileURL(for id: UUID) -> URL? {
        workspace.fileStatus(for: id).revealURL
    }
}
