import Foundation
import MoongateCore

// MARK: - Menu commands

/// What the menu commands of the main window may do right now. It is worked
/// out from the selection alone, so the menu, the toolbar and the tests agree.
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
        var canRemove: (UUID) -> Bool
        var canTrash: (UUID) -> Bool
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
    var canRemove = false
    var canTrash = false

    /// The one video a single-item command acts on.
    var single: UUID? { targets.count == 1 ? targets.first : nil }

    static func evaluate(
        selection: Set<UUID>,
        openItemID: UUID?,
        order: [UUID],
        facts: Facts
    ) -> BrowseCommandAvailability {
        var result = BrowseCommandAvailability()
        result.targets = targets(selection: selection, openItemID: openItemID, order: order)
            .filter(facts.exists)
        let single = result.single

        result.canGoBack = openItemID != nil
        // The activity button and the library's own tools live on the library
        // page, not on the full page.
        result.canShowActivity = openItemID == nil
        result.canOpen = openItemID == nil && single != nil
        result.canReveal = result.targets.contains(where: facts.hasFile)
        result.canCopySourceLink = single.map(facts.hasSourceLink) ?? false
        if !result.targets.isEmpty {
            result.pinChange = result.targets.contains { !facts.isPinned($0) } ? .pin : .unpin
        }
        // Several videos leave the library in one step that one Undo takes
        // back; the Trash asks about one video at a time.
        result.canRemove = result.targets.contains(where: facts.canRemove)
        result.canTrash = single.map(facts.canTrash) ?? false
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

extension BrowseModel {
    /// The library's order, for commands that act on several videos.
    var commandOrder: [UUID] { cards.map(\.id) }

    var canGoBack: Bool { !path.isEmpty }

    /// Leaves the full page. The video stays selected in the library.
    func goBack() {
        guard canGoBack else { return }
        path = []
    }
}

// MARK: - Window restoration

/// What the main window brings back after a relaunch. It is kept per window
/// in scene storage as one JSON string.
struct BrowseSceneState: Codable, Equatable {
    enum Destination: Codable, Equatable {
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
    var openItemID: UUID?

    init(
        destination: LibraryWorkspaceModel.SidebarDestination,
        layout: BrowseLayout,
        order: BrowseOrder,
        showsInspector: Bool,
        openItemID: UUID?
    ) {
        self.destination = Destination(destination)
        self.layout = layout.rawValue
        self.order = order.rawValue
        self.showsInspector = showsInspector
        self.openItemID = openItemID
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
    /// window falls back to the whole library.
    func sidebarDestination(knownTags: [String]) -> LibraryWorkspaceModel.SidebarDestination {
        guard case .tag(let name) = destination else {
            return LibraryWorkspaceModel.SidebarDestination(destination)
        }
        let match = knownTags.first {
            $0.compare(name, options: String.CompareOptions.caseInsensitive) == .orderedSame
        }
        return match.map { .tag($0) } ?? .all
    }

    /// The video to show again, if it is still in the library. Otherwise the
    /// window stays on the library page.
    func openItem(exists: (UUID) -> Bool) -> UUID? {
        guard let openItemID, exists(openItemID) else { return nil }
        return openItemID
    }
}

extension BrowseSceneState.Destination {
    init(_ destination: LibraryWorkspaceModel.SidebarDestination) {
        switch destination {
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
        case .all: self = .all
        case .active: self = .active
        case .needsAttention: self = .needsAttention
        case .completed: self = .completed
        case .pinned: self = .pinned
        case .tag(let name): self = .tag(name)
        }
    }
}
