import AppKit
import MoongateCore
import SwiftUI

/// What the menu bar needs from the front main window. The window publishes
/// it as a scene value, so commands always act on the window in front and
/// are disabled while another window, such as Settings, is key.
struct BrowseCommandTarget {
    let browse: BrowseModel
    let workspace: LibraryWorkspaceModel
    /// The Trash asks first; the window owns that dialog.
    let requestTrash: ([UUID]) -> Void
    let showActivity: () -> Void
    /// File > Import Videos: the window owns the open panel and the popover.
    var importVideos: () -> Void = {}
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

    /// The open player page's session, for the subtitle commands.
    var playbackSession: PlaybackSession? {
        get { self[PlaybackSessionKey.self] }
        set { self[PlaybackSessionKey.self] = newValue }
    }
}

@MainActor
extension BrowseCommandTarget {
    var availability: BrowseCommandAvailability {
        let workspace = workspace
        let browse = browse
        return BrowseCommandAvailability.evaluate(
            selection: browse.selection,
            openItemID: browse.openItemID,
            order: browse.commandOrder,
            facts: BrowseCommandAvailability.Facts(
                exists: { workspace.item(for: $0) != nil },
                isPinned: { workspace.item(for: $0)?.isPinned == true },
                hasFile: { browse.fileURL(for: $0) != nil },
                hasSourceLink: { workspace.copyableSourceLink(itemID: $0) != nil }
            )
        )
    }

    /// The task and Trash commands for the same videos as `availability`.
    func itemActions(for availability: BrowseCommandAvailability) -> BrowseItemActions {
        BrowseItemActions.evaluate(availability.targets, facts: browse.itemFacts)
    }

    func run(_ entry: BrowseItemEntry?) {
        guard let entry else { return }
        browse.run(entry, confirmTrash: requestTrash)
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
            SubtitleMenuItems(target: target, focusedSession: session, localizer: localizer)
        }
        CommandMenu(localizer.t(L.Library.menuVideo)) {
            BrowseVideoMenuItems(
                target: target, focusedSession: session, positions: target?.browse.playbackPositions ?? .shared,
                localizer: localizer
            )
        }
        CommandGroup(after: .importExport) {
            BrowseFileMenuItems(target: target, localizer: localizer)
        }
    }
}

// MARK: - File menu

/// Import Videos… and the Export submenu of the selected or open video.
private struct BrowseFileMenuItems: View {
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
        Divider()
        Button(localizer.t(L.Import.menuItem)) { target?.importVideos() }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(target == nil)
        let entries = target.map { $0.itemActions(for: $0.availability).export } ?? []
        Menu(localizer.t(L.Export.menu)) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                Button(entry.command.title(localizer: localizer)) { target?.run(entry) }
                    .disabled(!entry.isEnabled)
            }
        }
        .disabled(!entries.contains(where: \.isEnabled))
        Divider()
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

        layoutToggle(L.Library.viewAsGrid, .grid, key: "1", browse: browse)
        layoutToggle(L.Library.viewAsList, .list, key: "2", browse: browse)
        Menu(localizer.t(L.Library.sortBy)) {
            orderToggle(L.Library.sortRecent, .recent, key: "1", browse: browse)
            orderToggle(L.Library.sortAdded, .added, key: "2", browse: browse)
            orderToggle(L.Library.sortTitle, .title, key: "3", browse: browse)
        }
        .disabled(browse == nil)

        Button(localizer.t(L.Library.largerCovers)) { _ = browse?.enlargeCovers() }
            .keyboardShortcut("=", modifiers: .command)
            .disabled(browse?.layout != .grid || browse?.canEnlargeCovers != true || availability.canGoBack)
        Button(localizer.t(L.Library.smallerCovers)) { _ = browse?.shrinkCovers() }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(browse?.layout != .grid || browse?.canShrinkCovers != true || availability.canGoBack)

        Divider()

        // As in Finder: 显示检查器 here on every page, 显示简介 (⌘I) in the Video
        // menu. The toolbar button is the one named for the page's content.
        let inspectorTitle = BrowsePage.inspectorMenuTitleKey(isShown: target?.workspace.showInspector == true)
        Button(localizer.t(inspectorTitle)) {
            target?.workspace.toggleInspector()
        }
        .keyboardShortcut("i", modifiers: [.command, .option])
        .disabled(target == nil)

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
        _ key: String, _ layout: BrowseLayout, key shortcut: KeyEquivalent, browse: BrowseModel?
    ) -> some View {
        Toggle(localizer.t(key), isOn: Binding(
            get: { browse?.layout == layout },
            set: { if $0 { browse?.layout = layout } }
        ))
        .keyboardShortcut(shortcut, modifiers: .command)
        .disabled(browse == nil)
    }

    /// Finder's sort shortcuts.
    private func orderToggle(
        _ key: String, _ order: BrowseOrder, key shortcut: KeyEquivalent, browse: BrowseModel?
    ) -> some View {
        Toggle(localizer.t(key), isOn: Binding(
            get: { browse?.order == order },
            set: { if $0 { browse?.order = order } }
        ))
        .keyboardShortcut(shortcut, modifiers: [.command, .option, .control])
    }
}

// MARK: - Subtitles

/// The player's subtitle switch in the View menu, with its shortcuts. Disabled
/// unless a video's page is open, its picture is on screen, and it has that
/// subtitle.
private struct SubtitleMenuItems: View {
    let target: BrowseCommandTarget?
    let focusedSession: PlaybackSession?
    @ObservedObject var localizer: Localizer

    /// The page stays alive a moment after going back; only an open one counts.
    private var session: PlaybackSession? {
        target?.browse.openItemID == nil ? nil : focusedSession
    }

    static let shortcuts: [(SubtitleDisplayMode, KeyEquivalent)] = [
        (.original, "1"), (.translation, "2"), (.bilingual, "3"), (.off, "0"),
    ]

    var body: some View {
        Menu(localizer.t(L.Subtitles.modePicker)) {
            ForEach(Self.shortcuts, id: \.0) { mode, key in
                Toggle(SubtitleModePicker.title(mode, localizer: localizer), isOn: Binding(
                    get: { session?.mode == mode },
                    set: { if $0 { session?.select(mode) } }
                ))
                .keyboardShortcut(key, modifiers: [.command, .control])
                .disabled(session?.canSwitchMode != true || session?.availability.allows(mode) != true)
            }
        }
        .disabled(session == nil)

        // On-screen translations and term glosses: independent of the mode.
        SubtitleLayerToggles(session: session, localizer: localizer, showsShortcuts: true)

        Divider()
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

    @ViewBuilder
    private func items(_ target: BrowseCommandTarget?) -> some View {
        let availability = target?.availability ?? BrowseCommandAvailability()
        let actions = target?.itemActions(for: availability) ?? BrowseItemActions()
        let single = availability.single

        Button(localizer.t(L.Library.openItem)) {
            // In a text field the same keys move to the end of the text.
            guard !TextEditing.perform(#selector(NSResponder.moveToEndOfDocument(_:))) else { return }
            if let single { target?.browse.open(single) }
        }
        .keyboardShortcut(.downArrow, modifiers: .command)
        .disabled(!availability.canOpen)

        let restart = PlayFromBeginningTarget.resolve(
            page: availability.page, hasPlayer: focusedSession?.player != nil, actions: actions
        )
        Button(localizer.t(L.Library.playFromBeginning)) {
            switch restart {
            case .openPlayer?: focusedSession?.restartFromBeginning()
            case .item(let id)?: target?.browse.open(id, fromBeginning: true)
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

        // The card's one action, when Open and Show in Finder do not already
        // cover it: start, pause, resume, sign in, update components…
        if let primary = actions.primary, case .primary(let action) = primary.command,
           action != .play, action != .revealInFinder {
            Button(
                primary.title(localizer: localizer) { target?.workspace.componentsAreOutdated(for: $0) ?? false }
            ) { target?.run(primary) }
        }
        taskItem(.retry, in: actions, target: target)
        taskItem(.cancel, in: actions, target: target)
        if actions.entry(.changeOptions) != nil {
            taskItem(.changeOptions, in: actions, target: target)
        } else {
            taskItem(.reprocess, in: actions, target: target)
        }

        Divider()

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
            if let single { target?.workspace.copySourceLink(itemID: single) }
        }
        .disabled(!availability.canCopySourceLink)

        // The same file the toolbar's Share button offers.
        if let url = target?.workspace.selectedFiles.revealURL, single != nil {
            ShareLink(item: url) { Text(localizer.t(L.Library.share)) }
        } else {
            Button(localizer.t(L.Library.share)) {}
                .disabled(true)
        }

        Divider()

        Button(localizer.t(availability.pinChange == .unpin ? L.Library.unpin : L.Library.pin)) {
            guard let target, let change = availability.pinChange else { return }
            target.browse.setPinned(change == .pin, on: Set(availability.targets))
        }
        .disabled(availability.pinChange == nil)

        Divider()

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

/// Brings back the sidebar choice, layout, order, inspector and open video
/// of this window after a relaunch, and keeps them up to date.
struct BrowseSceneRestoration: ViewModifier {
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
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
            openItemID: browse.openItemID
        )
    }

    private func begin() {
        guard !isRestored, pending == nil else { return }
        guard let saved = BrowseSceneState.decode(stored) else {
            isRestored = true
            return
        }
        pending = saved
        if let layout = saved.browseLayout { browse.layout = layout }
        if let order = saved.browseOrder { browse.order = order }
        workspace.showInspector = saved.showsInspector
        // Tags are known once the library is read, so a tag is checked then.
        setDestination(workspace.isLoaded
            ? saved.sidebarDestination(knownTags: workspace.availableTags.map(\.name))
            : LibraryWorkspaceModel.SidebarDestination(saved.destination))
        finishIfLoaded()
    }

    private func finishIfLoaded() {
        guard workspace.isLoaded, let pending else { return }
        // A tag that is gone falls back to the whole library.
        let destination = pending.sidebarDestination(knownTags: workspace.availableTags.map(\.name))
        if destination != workspace.sidebarDestination { setDestination(destination) }
        openPendingItem()
    }

    private func setDestination(_ destination: LibraryWorkspaceModel.SidebarDestination) {
        guard destination != workspace.sidebarDestination else { return }
        waitsForDestination = true
        workspace.sidebarDestination = destination
    }

    private func openPendingItem() {
        guard workspace.isLoaded, !waitsForDestination, let saved = pending else { return }
        pending = nil
        if let id = saved.openItem(exists: { workspace.item(for: $0) != nil }) {
            browse.open(id, startsPlayback: false)
        }
        isRestored = true
        stored = current.encoded()
    }
}
