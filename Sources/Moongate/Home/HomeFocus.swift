import Foundation

/// A row of the home page that keyboard focus moves through.
enum HomeFocusSection: Hashable {
    /// The large picture: one stop, the video it shows.
    case hero
    case shelf(HomeShelf.Kind)
    /// The small library's grid; its rows come from the column count.
    case grid
}

/// Where keyboard focus is on the home page. The same video can be on two
/// rows, so the row is part of it.
struct HomeFocusTarget: Hashable {
    let section: HomeFocusSection
    let id: UUID
}

/// The home page as rows of stops for the keyboard: ← → along a row, ↑ ↓ to
/// the row above or below at the same place, as far as that row goes.
/// The page keeps the focus itself, because a lazy row has no view yet for
/// a card that is off screen, so the system's focus cannot move to it.
struct HomeFocusMap: Equatable {
    enum Direction { case left, right, up, down }

    let rows: [[HomeFocusTarget]]

    /// - Parameters:
    ///   - heroID: the video the picture shows now.
    ///   - gridColumns: how many cards one row of the grid holds.
    init(layout: HomeLayout, heroID: UUID?, gridColumns: Int) {
        var rows: [[HomeFocusTarget]] = []
        if let heroID, layout.hero.contains(where: { $0.id == heroID }) {
            rows.append([HomeFocusTarget(section: .hero, id: heroID)])
        } else if let first = layout.hero.first {
            rows.append([HomeFocusTarget(section: .hero, id: first.id)])
        }
        for shelf in layout.shelves where !shelf.cards.isEmpty {
            rows.append(shelf.cards.map { HomeFocusTarget(section: .shelf(shelf.kind), id: $0.id) })
        }
        let grid = layout.grid.map { HomeFocusTarget(section: .grid, id: $0.id) }
        let columns = max(1, gridColumns)
        rows += stride(from: 0, to: grid.count, by: columns).map { Array(grid[$0..<min($0 + columns, grid.count)]) }
        self.rows = rows
    }

    /// The first stop: the picture's Play, or the first card.
    var first: HomeFocusTarget? { rows.first?.first }

    /// An empty or attention-only collection has no Tab stop of its own.
    /// Its native replacement buttons and accessibility group remain present.
    var acceptsCollectionKeyboard: Bool { first != nil }

    /// The current actionable selection. A pointer/keyboard transition or a
    /// data update can outlive the old card until SwiftUI sends its callbacks.
    func keyboardTarget(_ target: HomeFocusTarget?, ownsKeyboard: Bool) -> HomeFocusTarget? {
        guard ownsKeyboard, let target, position(of: target) != nil else { return nil }
        return target
    }

    /// A late Back must not take a newly used collection stop (or the
    /// intentional blank pointer entry) or focus an inactive window.
    func keyboardReturnTarget(
        _ target: HomeFocusTarget, windowIsActive: Bool,
        ownsKeyboard: Bool, focus: HomeFocusTarget?
    ) -> HomeFocusTarget? {
        guard windowIsActive, !ownsKeyboard || focus == target else { return nil }
        return keyboardTarget(target, ownsKeyboard: true)
    }

    func position(of target: HomeFocusTarget) -> (row: Int, column: Int)? {
        for (row, stops) in rows.enumerated() {
            if let column = stops.firstIndex(of: target) { return (row, column) }
        }
        return nil
    }

    /// The stop one key press away. Nothing focused yet: the first stop. At
    /// an edge it stays where it is.
    func move(from target: HomeFocusTarget?, _ direction: Direction) -> HomeFocusTarget? {
        guard let target, let (row, column) = position(of: target) else { return first }
        switch direction {
        case .left: return rows[row][max(0, column - 1)]
        case .right: return rows[row][min(rows[row].count - 1, column + 1)]
        case .up:
            guard row > 0 else { return target }
            return rows[row - 1][min(column, rows[row - 1].count - 1)]
        case .down:
            guard row < rows.count - 1 else { return target }
            return rows[row + 1][min(column, rows[row + 1].count - 1)]
        }
    }

    /// Focus after the page changed: the same stop if it is still there, the
    /// picture if it was on the picture, the same video on another row, else the place it was at in `previous`, so
    /// focus does not jump to the top when a video finishes or goes.
    func resolve(_ target: HomeFocusTarget?, previous: HomeFocusMap) -> HomeFocusTarget? {
        guard let target else { return nil }
        if position(of: target) != nil { return target }
        // The picture turned by a click: still the picture, not the same video on a shelf.
        if target.section == .hero, let hero = first, hero.section == .hero { return hero }
        if let same = rows.lazy.flatMap({ $0 }).first(where: { $0.id == target.id }) { return same }
        guard !rows.isEmpty, let (row, column) = previous.position(of: target) else { return first }
        let stops = rows[min(row, rows.count - 1)]
        return stops[min(column, stops.count - 1)]
    }

    /// Focus when the page takes the keyboard: where it was, or the first
    /// stop for Tab. A click that gave the page the keyboard puts no ring
    /// anywhere (and scrolls nowhere); the card clicked opens on its own,
    /// and the first arrow press starts at the first stop.
    func entry(keeping current: HomeFocusTarget?, byClick: Bool) -> HomeFocusTarget? {
        if let current, position(of: current) != nil { return current }
        return byClick ? nil : first
    }

    /// The row a video or link was on, for focus coming back to the page:
    /// the first row that has it.
    func target(for id: UUID) -> HomeFocusTarget? {
        rows.lazy.flatMap { $0 }.first { $0.id == id }
    }
}

/// The large picture's pages, turned by Next, the dots, or ← → while the
/// picture has the keyboard.
enum HomeHeroPaging {
    /// The video after (or before) `shown`, round the end. Nil with one video.
    static func turn(_ ids: [UUID], from shown: UUID?, forward: Bool) -> UUID? {
        guard ids.count > 1 else { return nil }
        let index = shown.flatMap { ids.firstIndex(of: $0) } ?? 0
        let next = (index + (forward ? 1 : -1) + ids.count) % ids.count
        return ids[next]
    }
}

extension HomeMetrics {
    /// Columns of the small library's grid: as many cards of at least
    /// `minimum` as fit. Fixed, so ↑ ↓ know which card is under which.
    static func gridColumns(available: CGFloat, spacing: CGFloat, minimum: CGFloat = CoverCell.minimumWidth) -> Int {
        max(1, Int(((available + spacing) / (minimum + spacing)).rounded(.down)))
    }
}

/// What a click on a home card does (D1, 12-16): a video that plays here
/// plays at once, as a double-click in the grid does; one with a task on it,
/// a problem or a file that does not play here opens its page, where the one
/// thing to do is. Return on a focused card does the same.
enum HomeCardClick {
    static func playsAtOnce(primary: LibraryWorkspaceModel.ItemAction?, playback: EmbeddedPlayback) -> Bool {
        guard primary == .play else { return false }
        switch playback {
        // Not looked at yet: the player finds out, as it does from the grid.
        case .supported, .softwareDecodable, .checking: return true
        case .undecodable, .unavailable: return false
        }
    }
}
