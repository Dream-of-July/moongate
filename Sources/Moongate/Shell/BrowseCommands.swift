import AppKit
import AVKit
import MoongateCore
import SwiftUI

/// What the menu bar needs from the window in front: the main window, or
/// the player window acting on its video. The window publishes it as a scene
/// value, so commands always act on the window in front and are disabled
/// while another window, such as Settings, is key.
struct BrowseCommandTarget {
    let browse: BrowseModel
    let workspace: LibraryWorkspaceModel
    /// The Trash asks first; the window owns that dialog.
    let requestTrash: ([UUID]) -> Void
    let showActivity: () -> Void
    /// File > Import Videos: the window owns the open panel and the popover.
    var importVideos: () -> Void = {}
    /// The one link card selected, while it is still being added.
    var pendingAdd: PendingAddCommands? = nil
    /// The row a video is chosen in, for the player's Up Next: a home card's
    /// shelf, as its own buttons use. Nil takes the library's order.
    var upNext: (UUID) -> [UUID]? = { _ in nil }
    /// Set by the player window: the commands act on the video it shows, the
    /// inspector toggle and Find on its inspector.
    var player: PlayerWindowModel? = nil
}

/// What the Video menu can do to the one selected link card: the same as its
/// context menu.
struct PendingAddCommands {
    /// Nil when trying again cannot help (an unsupported link) or the link is
    /// still being read.
    let retry: (() -> Void)?
    let remove: () -> Void
    let copyLink: () -> Void
}

/// The Video menu's one task item. It is always there; its title follows the
/// selected video (start, pause, resume…) and it is disabled when the video
/// has no such action.
enum VideoMenuTaskSlot: Equatable {
    case entry(BrowseItemEntry)
    case retryPending
    /// A link card that trying again cannot help: still Retry, greyed out.
    case retryPendingUnavailable
    case unavailable

    static func resolve(actions: BrowseItemActions, pending: PendingAddCommands?) -> VideoMenuTaskSlot {
        if let pending { return pending.retry == nil ? .retryPendingUnavailable : .retryPending }
        guard let primary = actions.primary, case .primary(let action) = primary.command,
              action != .play, action != .revealInFinder else { return .unavailable }
        return .entry(primary)
    }

    var isEnabled: Bool { self != .unavailable && self != .retryPendingUnavailable }

    @MainActor
    func title(localizer: Localizer, componentsOutdated: (UUID) -> Bool) -> String {
        switch self {
        case .entry(let entry): return entry.title(localizer: localizer, componentsOutdated: componentsOutdated)
        case .retryPending, .retryPendingUnavailable: return localizer.t(L.Common.retry)
        // The name the item has most of the time, greyed out.
        case .unavailable: return localizer.t(L.Library.start)
        }
    }
}

private struct BrowseCommandTargetKey: FocusedValueKey {
    typealias Value = BrowseCommandTarget
}

private struct PlaybackSessionKey: FocusedValueKey {
    typealias Value = PlaybackSession
}

extension FocusedValues {
    var browseCommandTarget: BrowseCommandTarget? {
        get { self[BrowseCommandTargetKey.self] }
        set { self[BrowseCommandTargetKey.self] = newValue }
    }

    /// The player window's session, for the Controls menu.
    var playbackSession: PlaybackSession? {
        get { self[PlaybackSessionKey.self] }
        set { self[PlaybackSessionKey.self] = newValue }
    }
}

@MainActor
extension BrowseCommandTarget {
    /// The page of the window in front.
    var page: BrowsePage { player != nil ? .player : browse.page }

    var availability: BrowseCommandAvailability {
        let workspace = workspace
        let browse = browse
        let facts = BrowseCommandAvailability.Facts(
            exists: { workspace.item(for: $0) != nil },
            isPinned: { workspace.item(for: $0)?.isPinned == true },
            hasFile: { browse.fileURL(for: $0) != nil },
            hasSourceLink: { workspace.copyableSourceLink(itemID: $0) != nil }
        )
        if let player {
            return Self.playerAvailability(itemID: player.itemID, facts: facts)
        }
        var availability = BrowseCommandAvailability.evaluate(
            selection: browse.selection,
            openItemID: browse.openItemID,
            page: browse.page,
            order: browse.commandOrder,
            facts: facts
        )
        // The home page's shelves have no grid, list or order to change; a
        // search from it shows the grid again.
        availability.isHome = workspace.sidebarDestination == .home && HomeSwitch.isOn
        availability.showsHome = availability.isHome
            && workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return availability
    }

    /// In the player window the commands act on its video. There is no page
    /// to go back from: the window closes instead (Esc, ⌘W).
    static func playerAvailability(itemID: UUID?, facts: BrowseCommandAvailability.Facts) -> BrowseCommandAvailability {
        var availability = BrowseCommandAvailability.evaluate(
            selection: [], openItemID: itemID, page: .player, order: [], facts: facts
        )
        availability.canGoBack = false
        return availability
    }

    /// The file File ▸ Share… sends: the library's main result of the one
    /// video the commands act on, as the toolbar's Share does.
    func shareURL(for availability: BrowseCommandAvailability) -> URL? {
        availability.single.flatMap { workspace.fileStatus(for: $0).revealURL }
    }

    /// View ▸ Show Inspector (⌥⌘I): the window's own inspector.
    var inspectorIsShown: Bool { player?.showsInspector ?? workspace.showInspector }

    func toggleInspector() {
        if let player { player.toggleInspector() } else { workspace.toggleInspector() }
    }

    /// The task and Trash commands for the same videos as `availability`.
    func itemActions(for availability: BrowseCommandAvailability) -> BrowseItemActions {
        BrowseItemActions.evaluate(availability.targets, facts: browse.itemFacts)
    }

    func run(_ entry: BrowseItemEntry?) {
        guard let entry else { return }
        browse.run(entry, confirmTrash: requestTrash, upNext: upNext, player: player)
    }

    /// Open and Play from Beginning, with the same Up Next as a click.
    func open(_ id: UUID, fromBeginning: Bool = false) {
        browse.open(id, fromBeginning: fromBeginning, upNext: upNext(id))
    }
}

/// The new main window's View additions and its Video menu. Only used when
/// the new window is; the old window keeps its own commands.
struct BrowseCommands: Commands {
    let localizer: Localizer
    @FocusedValue(\.browseCommandTarget) private var target
    @FocusedValue(\.playbackSession) private var session

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            BrowseViewMenuItems(target: target, localizer: localizer)
        }
        CommandMenu(localizer.t(L.Library.menuVideo)) {
            BrowseVideoMenuItems(
                target: target, focusedSession: session, positions: target?.browse.playbackPositions ?? .shared,
                localizer: localizer
            )
        }
        // After Video: what the open video is doing.
        CommandMenu(localizer.t(L.Playback.menu)) {
            PlaybackMenuItems(target: target, focusedSession: session, localizer: localizer)
        }
    }
}

// MARK: - File menu

/// File > Import Videos…, next to New Download. The app's commands place it;
/// it reads the front main window itself.
struct ImportVideosMenuItem: View {
    @ObservedObject var localizer: Localizer
    @FocusedValue(\.browseCommandTarget) private var target

    var body: some View {
        Button(localizer.t(L.Import.menuItem)) { target?.importVideos() }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(target == nil)
    }
}

/// File > Share… and the Export submenu of the selected or open video, after
/// Close, as Finder and Photos have Share in the File menu.
struct BrowseShareExportMenuItems: View {
    @ObservedObject var localizer: Localizer
    @FocusedValue(\.browseCommandTarget) private var target

    var body: some View {
        if let target {
            WorkspaceObserver(workspace: target.workspace) { items(target) }
        } else {
            items(nil)
        }
    }

    @ViewBuilder
    private func items(_ target: BrowseCommandTarget?) -> some View {
        Divider()
        let availability = target?.availability ?? BrowseCommandAvailability()
        // The same file the toolbar's Share button offers.
        if let url = target?.shareURL(for: availability) {
            ShareLink(item: url) { Text(localizer.t(L.Library.shareEllipsis)) }
        } else {
            Button(localizer.t(L.Library.shareEllipsis)) {}
                .disabled(true)
        }
        let entries = target.map { $0.itemActions(for: availability).export } ?? []
        Menu(localizer.t(L.Export.menu)) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                Button(entry.command.title(localizer: localizer)) { target?.run(entry) }
                    .disabled(!entry.isEnabled)
            }
        }
        .disabled(!entries.contains(where: \.isEnabled))
    }
}

// MARK: - View menu

private struct BrowseViewMenuItems: View {
    let target: BrowseCommandTarget?
    @ObservedObject var localizer: Localizer

    var body: some View {
        if let target {
            WorkspaceObserver(workspace: target.workspace) { items(target) }
        } else {
            items(nil)
        }
    }

    @ViewBuilder
    private func items(_ target: BrowseCommandTarget?) -> some View {
        let browse = target?.browse
        let availability = target?.availability ?? BrowseCommandAvailability()

        // A video's page has no grid, list or order of its own.
        let canArrange = availability.canArrange(hasWindow: browse != nil)
        layoutToggle(L.Library.viewAsGrid, .grid, key: "1", browse: browse, availability: availability)
        layoutToggle(L.Library.viewAsList, .list, key: "2", browse: browse, availability: availability)
        Menu(localizer.t(L.Library.sortBy)) {
            orderToggle(L.Library.sortRecent, .recent, key: "1", browse: browse, enabled: canArrange)
            orderToggle(L.Library.sortAdded, .added, key: "2", browse: browse, enabled: canArrange)
            orderToggle(L.Library.sortTitle, .title, key: "3", browse: browse, enabled: canArrange)
            Divider()
            directionToggle(L.Library.sortAscending, ascending: true, browse: browse)
            directionToggle(L.Library.sortDescending, ascending: false, browse: browse)
        }
        .disabled(!availability.canArrange(hasWindow: browse != nil))

        // Only the library's grid has covers to size, not a page over it or the player window.
        Button(localizer.t(L.Library.largerCovers)) { _ = browse?.enlargeCovers() }
            .keyboardShortcut("=", modifiers: .command)
            .disabled(browse?.layout != .grid || browse?.canEnlargeCovers != true || !canArrange)
        Button(localizer.t(L.Library.smallerCovers)) { _ = browse?.shrinkCovers() }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(browse?.layout != .grid || browse?.canShrinkCovers != true || !canArrange)

        Divider()

        // As in Finder: 显示检查器 here on every page, 显示简介 (⌘I) in the Video
        // menu. The toolbar button is the one named for the page's content.
        // The home page has no inspector, so the item is off there rather than
        // toggling one nobody can see.
        let canToggleInspector = availability.canToggleInspector(hasWindow: target != nil)
        let inspectorTitle = BrowsePage.inspectorMenuTitleKey(
            isShown: target?.inspectorIsShown == true && canToggleInspector
        )
        Button(localizer.t(inspectorTitle)) {
            target?.toggleInspector()
        }
        .keyboardShortcut("i", modifiers: [.command, .option])
        .disabled(!canToggleInspector)

        Button(localizer.t(L.Library.showActivity)) { target?.showActivity() }
            .keyboardShortcut("l", modifiers: [.command, .option])
            .disabled(!availability.canShowActivity)

        Divider()

        Button(localizer.t(L.Library.goBack)) { browse?.goBack() }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!availability.canGoBack)

        Divider()
    }

    private func layoutToggle(
        _ key: String, _ layout: BrowseLayout, key shortcut: KeyEquivalent, browse: BrowseModel?,
        availability: BrowseCommandAvailability
    ) -> some View {
        Toggle(localizer.t(key), isOn: Binding(
            get: { browse?.layout == layout },
            set: { if $0 { browse?.layout = layout } }
        ))
        .keyboardShortcut(shortcut, modifiers: .command)
        .disabled(!availability.canArrange(hasWindow: browse != nil))
    }

    private func directionToggle(_ key: String, ascending: Bool, browse: BrowseModel?) -> some View {
        Toggle(localizer.t(key), isOn: Binding(
            get: { browse?.orderIsAscending == ascending },
            set: { if $0 { browse?.orderIsAscending = ascending } }
        ))
    }

    /// Finder's sort shortcuts.
    private func orderToggle(
        _ key: String, _ order: BrowseOrder, key shortcut: KeyEquivalent, browse: BrowseModel?, enabled: Bool
    ) -> some View {
        Toggle(localizer.t(key), isOn: Binding(
            get: { browse?.order == order },
            set: { if $0 { browse?.order = order } }
        ))
        .keyboardShortcut(shortcut, modifiers: [.command, .option, .control])
        .disabled(!enabled)
    }
}

// MARK: - Controls menu

/// Play or Pause, the skips, Previous and Next Line, Speed and the subtitle
/// switch of the video in the player window. Every item keeps its place and
/// is disabled unless that window is in front with its picture on screen.
/// Space is not a shortcut here: a menu sees keys before the text being
/// typed, so the window handles it (`PlayerKeys`).
struct PlaybackMenuItems: View {
    let target: BrowseCommandTarget?
    let focusedSession: PlaybackSession?
    @ObservedObject var localizer: Localizer

    /// Only the player window's session counts, while that window is in front.
    private var session: PlaybackSession? {
        PlaybackMenuItems.session(page: target?.page, focused: focusedSession)
    }

    static func session(page: BrowsePage?, focused: PlaybackSession?) -> PlaybackSession? {
        page == .player ? focused : nil
    }

    var body: some View {
        let session = session
        let canControl = session?.canControlPlayback == true
        Button(localizer.t(session?.togglePauses == true ? L.Playback.pause : L.Playback.play)) {
            session?.togglePlayback()
        }
        .disabled(!canControl)

        Divider()

        Button(localizer.t(L.Playback.skipBack)) { session?.skip(by: -NowPlayingCommand.skipSeconds) }
            .disabled(!canControl)
        Button(localizer.t(L.Playback.skipForward)) { session?.skip(by: NowPlayingCommand.skipSeconds) }
            .disabled(!canControl)

        // ⌥← and ⌥→ move by word in a text field; there they stay the field's.
        Button(localizer.t(L.Playback.previousLine)) {
            guard !TextEditing.perform(#selector(NSResponder.moveWordLeft(_:))) else { return }
            session?.stepLine(forward: false)
        }
        .keyboardShortcut(.leftArrow, modifiers: .option)
        .disabled(session?.canStepLines != true)
        Button(localizer.t(L.Playback.nextLine)) {
            guard !TextEditing.perform(#selector(NSResponder.moveWordRight(_:))) else { return }
            session?.stepLine(forward: true)
        }
        .keyboardShortcut(.rightArrow, modifiers: .option)
        .disabled(session?.canStepLines != true)

        Divider()

        // The speeds of the system's playback bar, under its own names.
        Menu(localizer.t(L.Playback.speed)) {
            ForEach(AVPlaybackSpeed.systemDefaultSpeeds, id: \.rate) { speed in
                Toggle(PlayerTransportText.speed(speed.rate), isOn: Binding(
                    get: { session?.speed == speed.rate },
                    set: { if $0 { session?.setSpeed(speed.rate) } }
                ))
            }
        }
        .disabled(!canControl)

        Divider()

        // On-screen translations and term glosses below the modes, as in the
        // toolbar's subtitle menu.
        Menu(localizer.t(L.Subtitles.modePicker)) {
            SubtitleModeChoices(session: session, localizer: localizer, showsShortcuts: true)
            Divider()
            SubtitleLayerToggles(session: session, localizer: localizer, showsShortcuts: true)
        }
        .disabled(session == nil)
    }
}

// MARK: - Video menu

private struct BrowseVideoMenuItems: View {
    let target: BrowseCommandTarget?
    let focusedSession: PlaybackSession?
    /// Redraws Play from Beginning when a position is saved or forgotten.
    @ObservedObject var positions: PlaybackPositionStore
    @ObservedObject var localizer: Localizer

    var body: some View {
        if let target {
            WorkspaceObserver(workspace: target.workspace) { items(target) }
        } else {
            items(nil)
        }
    }

    /// Open, Quick Look, Play from Beginning | the subtitle question while it
    /// is asked, the task's one action, Retry, Cancel Task, Change Options |
    /// View Details, Show Info, Show in Finder, Copy Link | Pin, Move to
    /// Trash…. Every item keeps its place and is disabled when it cannot be
    /// used, so the menu does not change shape with the selection. A link
    /// still being added takes the task's place with Retry and the Trash's
    /// with Remove.
    @ViewBuilder
    private func items(_ target: BrowseCommandTarget?) -> some View {
        let availability = target?.availability ?? BrowseCommandAvailability()
        let actions = target?.itemActions(for: availability) ?? BrowseItemActions()
        let single = availability.single
        let pending = target?.pendingAdd

        Button(localizer.t(L.Library.openItem)) {
            // In a text field the same keys move to the end of the text.
            guard !TextEditing.perform(#selector(NSResponder.moveToEndOfDocument(_:))) else { return }
            if let single { target?.open(single) }
        }
        .keyboardShortcut(.downArrow, modifiers: .command)
        .disabled(!availability.canOpen)

        // Space does this in the grid and the list; Finder's ⌘Y here.
        Button(localizer.t(L.Library.quickLook)) { target?.browse.toggleQuickLook() }
            .keyboardShortcut("y", modifiers: .command)
            .disabled(!availability.canQuickLook)

        let restart = PlayFromBeginningTarget.resolve(
            page: availability.page, hasPlayer: focusedSession?.player != nil, actions: actions
        )
        Button(localizer.t(L.Library.playFromBeginning)) {
            switch restart {
            case .openPlayer?: focusedSession?.restartFromBeginning()
            case .item(let id)?: target?.open(id, fromBeginning: true)
            case nil: break
            }
        }
        .disabled(restart == nil)

        Divider()

        // The subtitle question the video's task asks, only while it asks.
        if let entry = actions.entry(.useOwnSubtitles) {
            Button(entry.command.title(localizer: localizer)) { target?.run(entry) }
        }
        if let entry = actions.entry(.translateWithAI) {
            Button(entry.command.title(localizer: localizer)) { target?.run(entry) }
        }

        // The card's one action in one fixed place: start, pause, resume, sign
        // in, update components… Open and Show in Finder have their own items.
        let slot = VideoMenuTaskSlot.resolve(actions: actions, pending: pending)
        Button(slot.title(localizer: localizer) { target?.workspace.componentsAreOutdated(for: $0) ?? false }) {
            switch slot {
            case .entry(let entry): target?.run(entry)
            case .retryPending: pending?.retry?()
            case .unavailable, .retryPendingUnavailable: break
            }
        }
        .disabled(!slot.isEnabled)
        if pending == nil {
            taskItem(.retry, in: actions, target: target)
        }
        taskItem(.cancel, in: actions, target: target)
        if actions.entry(.changeOptions) != nil {
            taskItem(.changeOptions, in: actions, target: target)
        } else {
            taskItem(.reprocess, in: actions, target: target)
        }

        Divider()

        // A click on a card plays it (D1), so its own page is opened here, as
        // from its "…" and context menus; off on that page. From the player
        // window it opens in the main window, which comes forward.
        Button(localizer.t(L.Library.viewDetails)) { target?.run(actions.entry(.showDetail)) }
            .disabled(actions.entry(.showDetail) == nil)

        Button(localizer.t(L.Library.viewInfo)) { target?.run(actions.entry(.showInfo)) }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(actions.entry(.showInfo) == nil)

        Button(localizer.t(L.Library.revealInFinder)) {
            guard let target else { return }
            reveal(availability.targets, in: target)
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .disabled(!availability.canReveal)

        Button(localizer.t(L.Library.copySourceLink)) {
            if let pending {
                pending.copyLink()
            } else if let single {
                target?.workspace.copySourceLink(itemID: single)
            }
        }
        .disabled(pending == nil && !availability.canCopySourceLink)

        Divider()

        Button(localizer.t(availability.pinChange == .unpin ? L.Library.unpin : L.Library.pin)) {
            guard let target, let change = availability.pinChange else { return }
            target.browse.setPinned(change == .pin, on: Set(availability.targets))
        }
        .disabled(availability.pinChange == nil)

        Divider()

        if let pending {
            // A link card is not a video: it is only taken off the list.
            Button(localizer.t(L.Add.remove)) {
                guard !TextEditing.perform(#selector(NSResponder.deleteToBeginningOfLine(_:))) else { return }
                pending.remove()
            }
            .keyboardShortcut(.delete, modifiers: .command)
        } else {
            // Several videos go together after one question, each video it
            // applies to; one still being worked on stays.
            Button(localizer.t(L.Library.moveToTrashEllipsis)) {
                // In a text field ⌘⌫ deletes to the start of the line.
                guard !TextEditing.perform(#selector(NSResponder.deleteToBeginningOfLine(_:))) else { return }
                target?.run(actions.entry(.moveToTrash))
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(actions.entry(.moveToTrash)?.isEnabled != true)
        }
    }

    /// A fixed place in the menu, disabled when the videos do not allow it.
    private func taskItem(_ command: BrowseItemCommand, in actions: BrowseItemActions, target: BrowseCommandTarget?) -> some View {
        let entry = actions.entry(command)
        return Button(command.title(localizer: localizer)) { target?.run(entry) }
            .disabled(entry?.isEnabled != true)
    }

    private func reveal(_ ids: [UUID], in target: BrowseCommandTarget) {
        if ids.count == 1, let id = ids.first {
            // Explains itself when the file has gone.
            target.workspace.revealInFinder(itemID: id)
            return
        }
        let urls = ids.compactMap { target.browse.fileURL(for: $0) }
        guard !urls.isEmpty else { return NSSound.beep() }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
}

// MARK: - Helpers

/// Menu items read the workspace as well as the window's model, so they are
/// redrawn when either changes.
private struct WorkspaceObserver<Content: View>: View {
    @ObservedObject var workspace: LibraryWorkspaceModel
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// Menu shortcuts reach the menu before a text field sees them. Where a
/// shortcut also edits text, the field being edited gets it instead. A menu
/// item chosen with the mouse always runs its command.
@MainActor
enum TextEditing {
    static func perform(_ selector: Selector) -> Bool {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
              givesKeysToText(editorIsEditable: editor.isEditable, eventType: NSApp.currentEvent?.type) else {
            return false
        }
        editor.doCommand(by: selector)
        return true
    }

    /// Only a pointer click is certainly not the shortcut being typed.
    nonisolated static func givesKeysToText(editorIsEditable: Bool, eventType: NSEvent.EventType?) -> Bool {
        guard editorIsEditable else { return false }
        switch eventType {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            return false
        default:
            return true
        }
    }
}

// MARK: - Window restoration

/// Brings back the sidebar choice, layout, order, inspector and video's page
/// of this window after a relaunch, and keeps them up to date. The player
/// window is not brought back: it opens when a video is played.
struct BrowseSceneRestoration: ViewModifier {
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    /// Whether the home page is on (`HomeSwitch`), read once for the window.
    var homeEnabled = HomeSwitch.isOn
    @SceneStorage("browse.scene") private var stored = ""
    @State private var pending: BrowseSceneState?
    @State private var isRestored = false
    /// Changing the sidebar closes the full page, so a video is opened again
    /// only after that change has been handled.
    @State private var waitsForDestination = false

    func body(content: Content) -> some View {
        content
            .onAppear(perform: begin)
            .onChange(of: workspace.isLoaded) { finishIfLoaded() }
            .onChange(of: workspace.sidebarDestination) {
                guard waitsForDestination else { return }
                waitsForDestination = false
                // After the window's own handler has closed the page.
                DispatchQueue.main.async { openPendingItem() }
            }
            .onChange(of: current) { _, state in
                if isRestored { stored = state.encoded() }
            }
    }

    private var current: BrowseSceneState {
        BrowseSceneState(
            destination: workspace.sidebarDestination,
            layout: browse.layout,
            order: browse.order,
            showsInspector: workspace.showInspector,
            openItemID: nil,
            detailItemID: browse.navigation.openDetailItemID
        )
    }

    private func begin() {
        guard !isRestored, pending == nil else { return }
        guard let saved = BrowseSceneState.decode(stored) else {
            // Nothing saved, or saved by a later version: where a new window starts.
            workspace.sidebarDestination = BrowseSceneState.destinationWithoutSavedState(homeEnabled: homeEnabled)
            isRestored = true
            return
        }
        pending = saved
        if let layout = saved.browseLayout { browse.layout = layout }
        if let order = saved.browseOrder { browse.order = order }
        workspace.showInspector = saved.showsInspector
        // Tags are known once the library is read, so a tag is checked then.
        setDestination(workspace.isLoaded
            ? saved.sidebarDestination(
                knownTags: workspace.availableTags.map(\.name),
                homeEnabled: homeEnabled,
                needsAttentionIsEmpty: workspace.needsAttentionCount == 0
            )
            : saved.storedDestination(homeEnabled: homeEnabled))
        finishIfLoaded()
    }

    private func finishIfLoaded() {
        guard workspace.isLoaded, let pending else { return }
        // A completion notification that launched (or brought back) the window
        // names the video to show; the window selects it right after this
        // (`ContentView.selectPendingLibraryItem`). Reopening the saved page
        // or sidebar choice would undo that, so only the layout is kept.
        if Self.yieldsToNotification(pendingItemID: AppWorkspaceCommand.pendingLibraryItemID, exists: { workspace.item(for: $0) != nil }) {
            self.pending = nil
            waitsForDestination = false
            isRestored = true
            stored = current.encoded()
            return
        }
        // A tag that is gone falls back to the whole library; an empty Needs
        // Attention, which the sidebar hides, to where a new window starts.
        let destination = pending.sidebarDestination(
            knownTags: workspace.availableTags.map(\.name),
            homeEnabled: homeEnabled,
            needsAttentionIsEmpty: workspace.needsAttentionCount == 0
        )
        if destination != workspace.sidebarDestination { setDestination(destination) }
        openPendingItem()
    }

    /// Whether a notification's video is about to be selected.
    static func yieldsToNotification(pendingItemID: UUID?, exists: (UUID) -> Bool) -> Bool {
        pendingItemID.map(exists) == true
    }

    private func setDestination(_ destination: LibraryWorkspaceModel.SidebarDestination) {
        guard destination != workspace.sidebarDestination else { return }
        waitsForDestination = true
        workspace.sidebarDestination = destination
    }

    private func openPendingItem() {
        guard workspace.isLoaded, !waitsForDestination, let saved = pending else { return }
        pending = nil
        let exists = { (id: UUID) in workspace.item(for: id) != nil }
        if let id = saved.detailItem(exists: exists) {
            browse.showDetail(id)
        }
        isRestored = true
        stored = current.encoded()
    }
}
