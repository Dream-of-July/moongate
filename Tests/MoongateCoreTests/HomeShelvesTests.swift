import Foundation
import MoongateMobileCore
import XCTest
@testable import Moongate

/// The home page's rows, worked out from the library's cards alone.
@MainActor
final class HomeShelvesTests: XCTestCase {

    private func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!
    }

    private func card(
        _ n: Int, added: TimeInterval = 0, pinned: Bool = false,
        watched: (seconds: Double, savedAt: TimeInterval)? = nil,
        activity: ItemCard.Activity? = nil, failed: Bool = false, link: String? = nil, cancelled: Bool = false
    ) -> ItemCard {
        ItemCard(
            id: id(n), title: "Video \(n)", coverURL: nil,
            status: LibraryStatusLine(text: "", symbol: "", tone: .normal, isComplete: activity == nil && !failed && !cancelled),
            activity: activity,
            failure: failed ? Failure(kind: .network, message: "No network", action: nil) : nil,
            isPinned: pinned, site: "YouTube",
            addedAt: Date(timeIntervalSince1970: added),
            watched: watched.map {
                PlaybackPosition(seconds: $0.seconds, duration: 600, savedAt: Date(timeIntervalSince1970: $0.savedAt))
            },
            link: link
        )
    }

    private let running = ItemCard.Activity(progress: 0.4, isPaused: false, detail: "")

    /// A library past the small-library rule: videos 1…12, newest last.
    private func library(_ count: Int = 12) -> [ItemCard] {
        (1...count).map { card($0, added: TimeInterval($0)) }
    }

    private func kinds(_ layout: HomeLayout) -> [HomeShelf.Kind] { layout.shelves.map(\.kind) }

    // MARK: Order

    func testTheRowsComeInTheirOrderAndEqualDatesFallBackToTheID() {
        var cards = library()
        // Two videos added at the same moment: the id decides, whatever the input order.
        cards.append(card(21, added: 50))
        cards.insert(card(20, added: 50), at: 0)
        let layout = HomeShelves.build(cards: cards, working: [], attention: [])
        let shuffled = HomeShelves.build(cards: cards.reversed(), working: [], attention: [])
        XCTAssertEqual(layout, shuffled, "Same library, same page")
        XCTAssertEqual(layout.hero.map(\.id), [id(20), id(21), id(12), id(11), id(10)],
                       "Newest first, at most five")
        XCTAssertEqual(kinds(layout), [.recentlyAdded])
        XCTAssertEqual(layout.shelves[0].cards.first?.id, id(9), "The picture's videos are not repeated under it")
    }

    func testContinueWatchingComesFirstAndLeadsThePicture() {
        var cards = library()
        cards[2] = card(3, added: 3, watched: (120, 100))
        cards[4] = card(5, added: 5, watched: (300, 200))
        let layout = HomeShelves.build(cards: cards, working: [], attention: [])
        XCTAssertEqual(layout.hero.first?.id, id(5), "The video watched last")
        XCTAssertEqual(kinds(layout), [.continueWatching, .recentlyAdded])
        XCTAssertEqual(layout.shelves[0].cards.map(\.id), [id(3)], "Video 5 is in the picture above")
        XCTAssertEqual(HomeShelves.minutesLeft(try XCTUnwrap(cards[4].watched)), 5)
    }

    func testTheRowUnderThePictureDoesNotRepeatItWhenContinueWatchingEmpties() {
        var cards = library()
        // The only video left part-way is the picture's first, so Continue
        // Watching has nothing else and Recently Added is the row under it.
        cards[0] = card(1, added: 1, watched: (120, 100))
        let layout = HomeShelves.build(cards: cards, working: [], attention: [])
        XCTAssertEqual(layout.hero.map(\.id), [id(1), id(12), id(11), id(10), id(9)])
        XCTAssertEqual(kinds(layout), [.recentlyAdded])
        let heroIDs = Set(layout.hero.map(\.id))
        XCTAssertFalse(layout.shelves[0].cards.contains { heroIDs.contains($0.id) },
                       "The picture's videos are not repeated in the row under it")
        XCTAssertEqual(layout.shelves[0].cards.first?.id, id(8))
    }

    func testOnlyVideosThatPlayAreInThePicture() {
        // A small library whose newest is a cancelled download.
        var small = (1...4).map { card($0, added: TimeInterval($0)) }
        small.append(card(5, added: 5, cancelled: true))
        let smallLayout = HomeShelves.build(cards: small, working: [], attention: [])
        XCTAssertEqual(smallLayout.hero.map(\.id), [id(4)], "The picture offers Play, so it is a video that plays")
        XCTAssertEqual(smallLayout.grid.map(\.id), [id(5), id(3), id(2), id(1)], "The cancelled one is still in the grid")

        var cards = library()
        cards[11] = card(12, added: 12, cancelled: true)
        let layout = HomeShelves.build(cards: cards, working: [], attention: [])
        XCTAssertFalse(layout.hero.contains { $0.id == id(12) })
        XCTAssertEqual(layout.hero.count, HomeShelves.heroLimit)

        let nothingPlays = HomeShelves.build(cards: [card(1, cancelled: true)], working: [], attention: [])
        XCTAssertTrue(nothingPlays.hero.isEmpty)
        XCTAssertEqual(nothingPlays.grid.map(\.id), [id(1)])
    }

    func testAPastedLinkPutsTheProcessingRowFirst() {
        var cards = library()
        cards[0] = card(1, added: 1, activity: running)
        cards[1] = card(2, added: 2, watched: (120, 100))
        // Two left part-way: the newer is in the picture, the other in the row.
        cards[2] = card(3, added: 3, watched: (120, 50))
        let link = card(99, added: 1000, activity: ItemCard.Activity(progress: nil, isPaused: false, detail: ""),
                        link: "https://example.com/v")
        let quiet = HomeShelves.build(cards: cards, working: [id(1)], attention: [])
        XCTAssertEqual(kinds(quiet), [.continueWatching, .processing, .recentlyAdded])

        let pasted = HomeShelves.build(cards: cards, working: [id(1)], attention: [], links: [link])
        XCTAssertEqual(kinds(pasted), [.processing, .continueWatching, .recentlyAdded])
        XCTAssertEqual(pasted.shelves[0].cards.map(\.id), [id(99), id(1)], "The link, then the running task")
    }

    func testWhatNeedsThePersonIsOnNoShelfButCountedOnce() {
        var cards = library()
        cards[11] = card(12, added: 12, failed: true)
        let layout = HomeShelves.build(cards: cards, working: [], attention: [id(11)], failedLinks: 2)
        XCTAssertEqual(layout.attentionCount, 4, "Two videos and two links")
        let shown = Set(layout.hero.map(\.id) + layout.shelves.flatMap(\.cards).map(\.id))
        XCTAssertFalse(shown.contains(id(11)))
        XCTAssertFalse(shown.contains(id(12)))
    }

    func testPinnedAndTagRowsNeedThreeVideosAndOnlyTheTopSixTagsGetARow() {
        var cards = library(20)
        for n in [1, 2] { cards[n - 1] = card(n, added: TimeInterval(n), pinned: true) }
        var tags: [UUID: [String]] = [:]
        // Tag "T0" on 9 videos … "T7" on 2: the six biggest get rows, those under three do not.
        for (index, name) in (0..<8).map({ "T\($0)" }).enumerated() {
            for n in 1...(9 - index) { tags[id(n), default: []].append(name) }
        }
        let layout = HomeShelves.build(cards: cards, working: [], attention: [], tags: tags)
        XCTAssertEqual(kinds(layout), [.recentlyAdded] + ["T0", "T1", "T2", "T3", "T4", "T5"].map { .tag($0) },
                       "Two pinned videos make no row; T6 and T7 are past the six")

        for n in [3] { cards[n - 1] = card(n, added: TimeInterval(n), pinned: true) }
        let three = HomeShelves.build(cards: cards, working: [], attention: [])
        XCTAssertEqual(kinds(three), [.recentlyAdded, .pinned])
        XCTAssertEqual(three.shelves[1].destination, .pinned, "Its title leads somewhere")
        XCTAssertNil(three.shelves[0].destination, "The sidebar has no Recently Added")
    }

    func testARowHoldsAtMostTwentyVideos() {
        let layout = HomeShelves.build(cards: library(40), working: [], attention: [])
        XCTAssertEqual(layout.shelves.first?.cards.count, 20)
    }

    // MARK: Small libraries and empty ones

    func testASmallLibraryIsThePictureAndOneGrid() {
        let cards = (1...8).map { card($0, added: TimeInterval($0)) }
        let layout = HomeShelves.build(cards: cards, working: [], attention: [])
        XCTAssertEqual(layout.hero.map(\.id), [id(8)])
        XCTAssertEqual(layout.grid.map(\.id), (1...7).reversed().map(id), "Everything else, once")
        XCTAssertTrue(layout.shelves.isEmpty)
    }

    func testOnlyTasksShowOnlyTheProcessingRow() {
        let cards = [card(1, activity: running), card(2, activity: running)]
        let layout = HomeShelves.build(cards: cards, working: [id(1), id(2)], attention: [])
        XCTAssertTrue(layout.hero.isEmpty)
        XCTAssertTrue(layout.grid.isEmpty)
        XCTAssertEqual(kinds(layout), [.processing])
        XCTAssertEqual(layout.shelves[0].destination, .active)
    }

    func testAnEmptyLibraryShowsNothing() {
        XCTAssertTrue(HomeShelves.build(cards: [], working: [], attention: []).isEmpty)
        XCTAssertFalse(HomeShelves.build(cards: [], working: [], attention: [], failedLinks: 1).isEmpty,
                       "A link that could not be read still needs the person")
    }

    /// The bar that led to Needs Attention is gone (12-16), so a page whose
    /// every video needs the person says so rather than stay blank.
    func testWhenEverythingNeedsThePersonThePageSaysSo() {
        let failed = HomeShelves.build(cards: [card(1, added: 1, failed: true)], working: [], attention: [])
        XCTAssertTrue(failed.onlyNeedsAttention)
        XCTAssertTrue(HomeShelves.build(cards: [], working: [], attention: [], failedLinks: 1).onlyNeedsAttention)
        XCTAssertFalse(HomeShelves.build(cards: [], working: [], attention: []).onlyNeedsAttention,
                       "An empty library is the window's empty state")
        XCTAssertFalse(HomeShelves.build(cards: library(), working: [], attention: [id(11)]).onlyNeedsAttention,
                       "With anything to watch, only the sidebar counts them")
        let working = HomeShelves.build(cards: [card(1, activity: running), card(2, failed: true)], working: [id(1)], attention: [])
        XCTAssertFalse(working.onlyNeedsAttention, "The processing row is something to show")
    }

    // MARK: Sizes

    /// D3 (12-16): the picture fills the first screen less the first row's
    /// peek, never under 360. It replaces 12-14's 45 % between 240 and 520.
    func testThePictureFillsTheFirstScreenAndTheFirstRowPeeksUnderIt() {
        XCTAssertEqual(HomeMetrics.heroHeight(windowHeight: 848), 678)
        XCTAssertEqual(HomeMetrics.heroHeight(windowHeight: 508), 360, "The smallest window, 560 less its toolbar")
        XCTAssertEqual(HomeMetrics.heroHeight(windowHeight: 300), 360)
        XCTAssertEqual(HomeMetrics.heroHeight(windowHeight: 2000), 1830, "No longer stops at 520")
        // Under it, the row's title and the top of its cards: some, never the whole row.
        let card = HomeMetrics.cardWidth(available: 980 - 200 - 48, spacing: Spacing.xxl)
        let title = Spacing.xxl + 30 + Spacing.lg
        for page in [508, 848, 1400] as [CGFloat] {
            let below = page - HomeMetrics.heroHeight(windowHeight: page)
            XCTAssertGreaterThan(below, title + 40, "The cards' tops show at \(page)")
            XCTAssertLessThan(below, title + CoverCell.height(forWidth: card), "Not the whole row at \(page)")
        }
    }

    func testCardsLeaveHalfOfTheNextOneShowing() {
        let width = HomeMetrics.cardWidth(available: 932, spacing: 20)
        XCTAssertGreaterThanOrEqual(width, CoverCell.minimumWidth)
        let shown = (932 + 20) / (width + 20)
        XCTAssertEqual(shown - shown.rounded(.down), 0.5, accuracy: 0.1)
        XCTAssertEqual(HomeMetrics.cardWidth(available: 100, spacing: 20), CoverCell.minimumWidth)
    }

    // MARK: The switch

    func testTheHomePageIsOnUnlessSwitchedOff() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "HomeShelvesTests.\(UUID())"))
        XCTAssertTrue(HomeSwitch.isOn(in: defaults))
        defaults.set(false, forKey: HomeSwitch.key)
        XCTAssertFalse(HomeSwitch.isOn(in: defaults))
    }

    func testHomeStringsExistInEveryLanguage() {
        for key in [L.Home.title, L.Home.continueWatching, L.Home.processing, L.Home.recentlyAdded,
                    L.Home.needsAttentionCount, L.Home.resumeMinutesLeft, L.Home.heroPage, L.Home.heroNext,
                    L.Home.seeAll] {
            for language in ResolvedLanguage.allCases {
                XCTAssertNotEqual(LocalizedStrings.string(key, language: language), key, "\(key) in \(language)")
            }
        }
        XCTAssertEqual(LocalizedStrings.format(L.Home.resumeMinutesLeft, language: .zhHans, [12]), "继续播放 · 剩 12 分钟")
        // zh-Hant counts videos with 支, as the rest of the app does.
        XCTAssertEqual(LocalizedStrings.format(L.Home.needsAttentionCount, language: .zhHant, [2]), "2 支影片需要處理")
    }
}
