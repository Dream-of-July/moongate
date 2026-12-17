import Foundation
import MoongateMobileCore

/// The switch behind the home page, so a problem can be undone by turning it
/// off: the sidebar loses 首页 and a new window starts in All Videos again.
/// Not in Settings (fewer settings); `defaults write <bundle id> browse.home -bool NO`.
enum HomeSwitch {
    static let key = "browse.home"

    /// On unless switched off: this build shows the home page.
    static func isOn(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    static var isOn: Bool { isOn(in: .standard) }
}

/// One row of the home page.
struct HomeShelf: Identifiable, Equatable {
    enum Kind: Hashable {
        case continueWatching
        case processing
        case recentlyAdded
        case pinned
        case tag(String)
    }

    let kind: Kind
    let cards: [ItemCard]

    var id: Kind { kind }

    /// Where its title leads, for the rows the sidebar has a place for.
    /// Continue Watching and Recently Added have none, so no arrow.
    var destination: LibraryWorkspaceModel.SidebarDestination? {
        switch kind {
        case .continueWatching, .recentlyAdded: nil
        case .processing: .active
        case .pinned: .pinned
        case .tag(let name): .tag(name)
        }
    }
}

/// What the home page shows, worked out from the library's cards alone, so
/// the same library always gives the same page.
struct HomeLayout: Equatable {
    /// Videos and links that need the person. They are on no shelf; the
    /// sidebar's Needs Attention leads to them.
    var attentionCount = 0
    /// The large picture's videos, at most `HomeShelves.heroLimit`.
    var hero: [ItemCard] = []
    var shelves: [HomeShelf] = []
    /// A small library: one grid under the picture instead of shelves, so the
    /// same video is not on every row.
    var grid: [ItemCard] = []

    /// Nothing at all to show; the window's empty state takes over.
    var isEmpty: Bool { attentionCount == 0 && hero.isEmpty && shelves.isEmpty && grid.isEmpty }

    /// Everything there is needs the person: the page says how many and
    /// leads to them, rather than stay blank.
    var onlyNeedsAttention: Bool { attentionCount > 0 && hero.isEmpty && shelves.isEmpty && grid.isEmpty }

    /// The row a video was opened from, for the player's Up Next: the first
    /// shelf that has it, else the grid. The large picture is no row.
    func upNextOrder(containing id: UUID) -> [UUID] {
        if let shelf = shelves.first(where: { $0.cards.contains { $0.id == id } }) { return shelf.cards.map(\.id) }
        if grid.contains(where: { $0.id == id }) { return grid.map(\.id) }
        return []
    }
}

/// The video the player offers once one ends: the next one after it in the
/// row or the list it was opened from that can play now. None at the end of
/// the row; it never wraps around, and never plays by itself.
enum UpNext {
    static func next(after id: UUID, in order: [UUID], canPlay: (UUID) -> Bool) -> UUID? {
        guard let index = order.firstIndex(of: id) else { return nil }
        return order[(index + 1)...].first(where: canPlay)
    }
}

/// Builds the home page. Pure: the inputs are the cards the library page
/// shows, so it is pinned by tests. Equal dates fall back to the id, so the
/// order never depends on how the input happened to be sorted.
enum HomeShelves {
    static let heroLimit = 5
    static let shelfLimit = 20
    /// Rows with fewer cards are left out, apart from Continue Watching and
    /// Processing: a row of one or two reads as a mistake.
    static let shelfMinimum = 3
    static let tagShelfLimit = 6
    /// Up to this many finished videos the page is the picture and one grid.
    static let smallLibraryLimit = 8

    /// - Parameters:
    ///   - cards: every video in the library, as the grid would show them.
    ///   - working: videos a task is working on, or waiting for one.
    ///   - attention: videos that need the person.
    ///   - tags: each video's tags.
    ///   - links: links being added that have not failed, newest first.
    ///   - failedLinks: links that could not be read.
    static func build(
        cards: [ItemCard],
        working: Set<UUID>,
        attention: Set<UUID>,
        tags: [UUID: [String]] = [:],
        links: [ItemCard] = [],
        failedLinks: Int = 0
    ) -> HomeLayout {
        var layout = HomeLayout()
        let needsPerson = attention.union(cards.filter { $0.failure != nil }.map(\.id))
        layout.attentionCount = cards.filter { needsPerson.contains($0.id) }.count + failedLinks

        let processing = links + newestFirst(cards.filter { working.contains($0.id) && !needsPerson.contains($0.id) })
        let finished = cards.filter { !working.contains($0.id) && !needsPerson.contains($0.id) && $0.activity == nil }
        let processingShelf = processing.isEmpty
            ? nil : HomeShelf(kind: .processing, cards: Array(processing.prefix(shelfLimit)))

        // Only these offer Play: a cancelled download is in the rows, not the picture.
        let playable = finished.filter(\.status.isComplete)
        let continueWatching = playable
            .filter { $0.showsWatchedProgress }
            .sorted { lhs, rhs in
                let left = lhs.watched?.savedAt ?? .distantPast
                let right = rhs.watched?.savedAt ?? .distantPast
                return left != right ? left > right : lhs.id.uuidString < rhs.id.uuidString
            }
        let recent = newestFirst(finished)

        if finished.count <= smallLibraryLimit {
            // One picture, then the rest in a grid: with this few videos,
            // shelves would repeat the same ones row after row.
            layout.hero = Array((continueWatching.first.map { [$0] } ?? Array(newestFirst(playable).prefix(1))))
            let shown = Set(layout.hero.map(\.id))
            layout.grid = recent.filter { !shown.contains($0.id) }
            layout.shelves = processingShelf.map { [$0] } ?? []
            return layout
        }

        var hero: [ItemCard] = []
        for card in Array(continueWatching.prefix(1)) + newestFirst(playable) + newestFirst(playable.filter(\.isPinned))
        where hero.count < heroLimit && !hero.contains(where: { $0.id == card.id }) {
            hero.append(card)
        }
        layout.hero = hero

        var shelves: [HomeShelf] = []
        if !continueWatching.isEmpty { shelves.append(HomeShelf(kind: .continueWatching, cards: continueWatching)) }
        if let processingShelf {
            // A link just pasted is what the person looks for: its row comes first.
            if links.isEmpty { shelves.append(processingShelf) } else { shelves.insert(processingShelf, at: 0) }
        }
        shelves.append(HomeShelf(kind: .recentlyAdded, cards: recent))
        shelves.append(HomeShelf(kind: .pinned, cards: newestFirst(finished.filter(\.isPinned))))
        for tag in topTags(finished, tags: tags) {
            shelves.append(HomeShelf(
                kind: .tag(tag),
                cards: newestFirst(finished.filter { (tags[$0.id] ?? []).contains(tag) })
            ))
        }

        // The picture's videos are not repeated in the first row of videos
        // that shows, whichever that is once empty rows are left out.
        // Processing holds no finished video, so it does not count.
        let heroIDs = Set(hero.map(\.id))
        var heroIsLeftOut = false
        layout.shelves = shelves.compactMap { shelf in
            var cards = shelf.cards
            let leavesOutHero = !heroIsLeftOut && shelf.kind != .processing
            if leavesOutHero { cards.removeAll { heroIDs.contains($0.id) } }
            cards = Array(cards.prefix(shelfLimit))
            switch shelf.kind {
            case .continueWatching, .processing:
                guard !cards.isEmpty else { return nil }
            case .recentlyAdded, .pinned, .tag:
                guard cards.count >= shelfMinimum else { return nil }
            }
            if leavesOutHero { heroIsLeftOut = true }
            return HomeShelf(kind: shelf.kind, cards: cards)
        }
        return layout
    }

    /// The tags with the most finished videos, then by name.
    static func topTags(_ cards: [ItemCard], tags: [UUID: [String]]) -> [String] {
        var counts: [String: Int] = [:]
        for card in cards {
            for tag in Set(tags[card.id] ?? []) { counts[tag, default: 0] += 1 }
        }
        return counts
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .prefix(tagShelfLimit)
            .map(\.key)
    }

    static func newestFirst(_ cards: [ItemCard]) -> [ItemCard] {
        cards.sorted { $0.addedAt != $1.addedAt ? $0.addedAt > $1.addedAt : $0.id.uuidString < $1.id.uuidString }
    }

    /// Whole minutes left of a video left part-way, at least one.
    static func minutesLeft(_ position: PlaybackPosition) -> Int {
        max(1, Int(((position.duration - position.seconds) / 60).rounded(.up)))
    }

    /// "剩 38 分钟", "剩 1 小时 53 分": the time left, beside a watched line
    /// and on the picture's info line, as Apple TV writes it under Play.
    @MainActor
    static func timeLeft(_ position: PlaybackPosition, localizer: Localizer) -> String {
        let minutes = minutesLeft(position)
        guard minutes >= 60 else { return localizer.t(L.Home.minutesLeft, minutes) }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? localizer.t(L.Home.hoursLeft, hours) : localizer.t(L.Home.hoursMinutesLeft, hours, rest)
    }
}

/// Sizes of the home page, from the window's size alone.
enum HomeMetrics {
    /// What shows of the first shelf under the picture: its title and the
    /// top of its cards, which says the page goes on.
    static let shelfPeek: CGFloat = 170
    /// The picture is never lower, even in the smallest window (980 × 560).
    static let minimumHeroHeight: CGFloat = 360

    /// The picture fills the first screen less the shelf's peek (D3, 12-16;
    /// it replaces 12-14's 45 % up to 520 pt). `windowHeight`: the page's
    /// height under the toolbar.
    static func heroHeight(windowHeight: CGFloat) -> CGFloat {
        max(windowHeight - shelfPeek, minimumHeroHeight)
    }

    /// Cards wide enough for their titles, and as many as fit with half of
    /// the next one showing, which says the row scrolls.
    static func cardWidth(available: CGFloat, spacing: CGFloat, minimum: CGFloat = CoverCell.minimumWidth) -> CGFloat {
        guard available > minimum else { return minimum }
        let whole = max(1, Int(((available - minimum / 2) / (minimum + spacing)).rounded(.down)))
        return max(minimum, ((available - CGFloat(whole) * spacing) / (CGFloat(whole) + 0.5)).rounded(.down))
    }
}
