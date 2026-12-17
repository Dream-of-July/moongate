import AppKit
import Foundation
import MoongateCore

// MARK: - Menu commands

/// What the menu commands may do right now, in the main window or the
/// player window, whichever is in front. It is worked out from the selection
/// or the open video alone, so the menu, the toolbar and the tests agree.
struct BrowseCommandAvailability: Equatable {
    enum PinChange: Equatable {
        case pin
        case unpin
    }

    /// What one video allows. Each answer is asked only when a command needs
    /// it, because some of them look at the disk.
    struct Facts {
        var exists: (UUID) -> Bool
        var isPinned: (UUID) -> Bool
        var hasFile: (UUID) -> Bool
        var hasSourceLink: (UUID) -> Bool
    }

    /// The videos the commands act on: the open one, or the selection in the
    /// order the library shows it.
    var targets: [UUID] = []
    var canOpen = false
    var canGoBack = false
    var canShowActivity = false
    var canReveal = false
    var canCopySourceLink = false
    /// Nil when there is nothing to pin.
    var pinChange: PinChange?

    /// The page the window in front shows, which decides what the inspector
    /// toggle and Find are about: `.player` is the player window.
    var page: BrowsePage = .library

    /// The one video a single-item command acts on.
    var single: UUID? { targets.count == 1 ? targets.first : nil }

    /// Grid, list and Sort By arrange the library page; a video's page has
    /// none of them, so they are disabled there, as the toolbar has them only
    /// on the library page.
    func canArrange(hasWindow: Bool) -> Bool { hasWindow && page == .library && !showsHome }

    /// The home page is shown in place of the grid.
    var showsHome = false
    /// The home page is chosen in the sidebar, also while a search from it
    /// shows results (its toolbar stays).
    var isHome = false

    /// The View menu's inspector item. The home page has none, nor do search
    /// results from it: it selects nothing and its toolbar has no inspector
    /// button. A video's page or the player opened over it has one.
    func canToggleInspector(hasWindow: Bool) -> Bool { hasWindow && (!(showsHome || isHome) || page != .library) }

    /// Quick Look previews the selected files on the library page, as Space
    /// does. The home page has no grid or list to preview from.
    var canQuickLook: Bool { page == .library && !showsHome && canReveal }

    /// `page`: the page in front; without it, the player when a video is open.
    static func evaluate(
        selection: Set<UUID>,
        openItemID: UUID?,
        page: BrowsePage? = nil,
        order: [UUID],
        facts: Facts
    ) -> BrowseCommandAvailability {
        var result = BrowseCommandAvailability()
        result.targets = targets(selection: selection, openItemID: openItemID, order: order)
            .filter(facts.exists)
        let single = result.single

        result.page = page ?? BrowsePage(openItemID: openItemID)
        // The player window has no page to go back from (`BrowseCommandTarget`).
        result.canGoBack = openItemID != nil
        // The activity button lives on the library page and on a video's
        // page, not in the player window.
        result.canShowActivity = result.page != .player
        // A video's page plays its video, as its Play button does.
        result.canOpen = result.page != .player && single != nil
        result.canReveal = result.targets.contains(where: facts.hasFile)
        result.canCopySourceLink = single.map(facts.hasSourceLink) ?? false
        if !result.targets.isEmpty {
            result.pinChange = result.targets.contains { !facts.isPinned($0) } ? .pin : .unpin
        }
        // Which of them may go to the Trash is decided by `BrowseItemActions`.
        return result
    }

    static func targets(selection: Set<UUID>, openItemID: UUID?, order: [UUID]) -> [UUID] {
        if let openItemID { return [openItemID] }
        let shown = order.filter(selection.contains)
        // The selection only holds shown videos; anything else keeps a stable order.
        let rest = selection.subtracting(shown).sorted { $0.uuidString < $1.uuidString }
        return shown + rest
    }
}

/// What Play from Beginning in the Video menu acts on: in the player window
/// its player, elsewhere the one video whose place is remembered.
enum PlayFromBeginningTarget: Equatable {
    case openPlayer
    case item(UUID)

    static func resolve(page: BrowsePage, hasPlayer: Bool, actions: BrowseItemActions) -> PlayFromBeginningTarget? {
        switch page {
        case .player:
            return hasPlayer ? .openPlayer : nil
        case .library, .detail:
            return actions.entry(.playFromBeginning)?.targets.first.map { .item($0) }
        }
    }
}

// MARK: - Pages

/// The pages of the windows, as the inspector and Find see them.
/// In the library the inspector holds the selected video's information and
/// Find goes to the library's search field. A video's page (detail) has the
/// same inspector and nothing to find. The player window has no library
/// search: its inspector's toggle is about the transcript, and Find searches
/// that transcript.
enum BrowsePage: Equatable {
    case library
    case detail
    /// The player window (`PlayerWindowModel`).
    case player

    init(openItemID: UUID?) {
        self = openItemID == nil ? .library : .player
    }

    /// The inspector's toolbar button and its View menu item.
    struct InspectorToggle: Equatable {
        let titleKey: String
        let systemImage: String
    }

    func inspectorToggle(isShown: Bool) -> InspectorToggle {
        switch self {
        case .library, .detail:
            return InspectorToggle(titleKey: isShown ? L.Library.hideInfo : L.Library.showInfo, systemImage: "info")
        case .player:
            return InspectorToggle(
                titleKey: isShown ? L.Subtitles.hideTranscript : L.Subtitles.showTranscript,
                systemImage: "text.quote"
            )
        }
    }

    /// The View menu item that shows and hides the inspector. As in Finder it
    /// is 显示检查器 (⌥⌘I) on every page, apart from Video ▸ 显示简介 (⌘I);
    /// the toolbar button is the one named for what the page shows in it.
    static func inspectorMenuTitleKey(isShown: Bool) -> String {
        isShown ? L.Library.hideInspector : L.Library.showInspector
    }

    /// What the player's inspector is asked when the inspector toggle shows
    /// it here: the toggle is named for the transcript, so it shows that tab.
    var requestOnShowingInspector: InspectorRequest? {
        self == .player ? InspectorRequest(tab: .transcript, focusesSearch: false) : nil
    }

    /// What Find asks of the player's inspector here; nil means the
    /// library's search field takes it.
    var findRequest: InspectorRequest? {
        self == .player ? InspectorRequest(tab: .transcript, focusesSearch: true) : nil
    }

    /// What Show Info asks of the player's inspector here: its information
    /// tab. In the library the inspector holds nothing else.
    var infoRequest: InspectorRequest? {
        self == .player ? InspectorRequest(tab: .info, focusesSearch: false) : nil
    }
}

/// A request to the player's inspector: show a tab and, for Find, put the
/// cursor in the transcript's search field. The inspector takes it back once
/// done.
struct InspectorRequest: Equatable, Identifiable {
    let id = UUID()
    let tab: PlayerInspectorTab
    let focusesSearch: Bool

    /// How long a focus request may wait for its search field (the
    /// transcript may still be loading, or have none). Later than that the
    /// cursor would jump into the field by surprise. Other requests are
    /// taken at once.
    var lifetime: Duration? { focusesSearch ? .seconds(2) : nil }
}

extension BrowseModel {
    /// The library's order, for commands that act on several videos.
    var commandOrder: [UUID] { cards.map(\.id) }

    var canGoBack: Bool { !path.isEmpty }

    /// Video > Quick Look: Space's preview, from the menu.
    func toggleQuickLook() {
        guard let toggle = quickLook.toggle else { return NSSound.beep() }
        toggle()
    }

    /// One page back: a video's page to the library or the home page. The
    /// video stays selected there.
    func goBack() {
        guard canGoBack else { return }
        navigation.goBack()
    }
}

// MARK: - Window restoration

/// What the main window brings back after a relaunch. It is kept per window
/// in scene storage as one JSON string.
struct BrowseSceneState: Codable, Equatable {
    enum Destination: Codable, Equatable {
        /// New with the home page. A version before it cannot read a state
        /// that has it and starts as it does with nothing saved.
        case home
        case all
        case active
        case needsAttention
        case completed
        case pinned
        case tag(String)
    }

    var destination: Destination
    /// Raw values, so a layout or an order that a later version drops is
    /// skipped instead of making the whole state unreadable.
    var layout: String
    var order: String
    var showsInspector: Bool
    /// The video that played on the whole page, in states saved before videos
    /// had their own window. Still read, so such a state is not lost, but no
    /// longer written or brought back: the player window does not reopen at
    /// launch.
    var openItemID: UUID?
    /// New with the video's page, and left out when there is none. A version
    /// before it skips the key: it brings back the library.
    var detailItemID: UUID?

    init(
        destination: LibraryWorkspaceModel.SidebarDestination,
        layout: BrowseLayout,
        order: BrowseOrder,
        showsInspector: Bool,
        openItemID: UUID?,
        detailItemID: UUID? = nil
    ) {
        self.destination = Destination(destination)
        self.layout = layout.rawValue
        self.order = order.rawValue
        self.showsInspector = showsInspector
        self.openItemID = openItemID
        self.detailItemID = detailItemID
    }

    var browseLayout: BrowseLayout? { BrowseLayout(rawValue: layout) }
    var browseOrder: BrowseOrder? { BrowseOrder(rawValue: order) }

    func encoded() -> String {
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Nil for nothing saved yet, or for something this version cannot read.
    static func decode(_ stored: String) -> BrowseSceneState? {
        guard !stored.isEmpty else { return nil }
        return try? JSONDecoder().decode(BrowseSceneState.self, from: Data(stored.utf8))
    }

    /// A tag that no video uses any more is gone from the sidebar, so the
    /// window falls back to the whole library. Needs Attention is hidden while
    /// nothing needs attention, so an empty one falls back to where a new
    /// window starts.
    func sidebarDestination(
        knownTags: [String], homeEnabled: Bool = true, needsAttentionIsEmpty: Bool = false
    ) -> LibraryWorkspaceModel.SidebarDestination {
        // The home page switched off: back to the whole library.
        if destination == .home, !homeEnabled { return .all }
        if destination == .needsAttention, needsAttentionIsEmpty {
            return Self.destinationWithoutSavedState(homeEnabled: homeEnabled)
        }
        guard case .tag(let name) = destination else {
            return LibraryWorkspaceModel.SidebarDestination(destination)
        }
        let match = knownTags.first {
            $0.compare(name, options: String.CompareOptions.caseInsensitive) == .orderedSame
        }
        return match.map { .tag($0) } ?? .all
    }

    /// As saved, before the library is read and says which tags exist.
    func storedDestination(homeEnabled: Bool = true) -> LibraryWorkspaceModel.SidebarDestination {
        destination == .home && !homeEnabled ? .all : LibraryWorkspaceModel.SidebarDestination(destination)
    }

    /// Where a window with nothing saved starts: the home page while it is on.
    /// A window that saved a place goes back there instead.
    static func destinationWithoutSavedState(homeEnabled: Bool) -> LibraryWorkspaceModel.SidebarDestination {
        homeEnabled ? .home : .all
    }

    /// The video's page to show again.
    func detailItem(exists: (UUID) -> Bool) -> UUID? {
        guard let detailItemID, exists(detailItemID) else { return nil }
        return detailItemID
    }
}

extension BrowseSceneState.Destination {
    init(_ destination: LibraryWorkspaceModel.SidebarDestination) {
        switch destination {
        case .home: self = .home
        case .all: self = .all
        case .active: self = .active
        case .needsAttention: self = .needsAttention
        case .completed: self = .completed
        case .pinned: self = .pinned
        case .tag(let name): self = .tag(name)
        }
    }
}

extension LibraryWorkspaceModel.SidebarDestination {
    /// As saved, before the library says whether a tag still exists.
    init(_ stored: BrowseSceneState.Destination) {
        switch stored {
        case .home: self = .home
        case .all: self = .all
        case .active: self = .active
        case .needsAttention: self = .needsAttention
        case .completed: self = .completed
        case .pinned: self = .pinned
        case .tag(let name): self = .tag(name)
        }
    }
}
