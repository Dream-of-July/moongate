import Foundation
import MoongateMobileCore
import XCTest
@testable import Moongate

/// The home page with the keyboard alone: every card is a key press away,
/// focus never jumps when the page changes, and the card with the keyboard
/// is what the Video menu acts on.
@MainActor
final class HomeFocusTests: XCTestCase {

    private func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!
    }

    private func card(_ n: Int) -> ItemCard {
        ItemCard(
            id: id(n), title: "Video \(n)", coverURL: nil,
            status: LibraryStatusLine(text: "", symbol: "", tone: .normal, isComplete: true),
            activity: nil, failure: nil, isPinned: false, site: "YouTube",
            addedAt: Date(timeIntervalSince1970: TimeInterval(n)), watched: nil, link: nil
        )
    }

    /// The picture with videos 1 and 2, a row of 3…7 and a row of 8…9.
    private func layout() -> HomeLayout {
        var layout = HomeLayout()
        layout.hero = [card(1), card(2)]
        layout.shelves = [
            HomeShelf(kind: .recentlyAdded, cards: (3...7).map(card)),
            HomeShelf(kind: .tag("Music"), cards: (8...9).map(card)),
        ]
        return layout
    }

    private func shelf(_ kind: HomeShelf.Kind, _ n: Int) -> HomeFocusTarget {
        HomeFocusTarget(section: .shelf(kind), id: id(n))
    }

    func testEveryCardIsReachableWithTheArrowsAlone() throws {
        let map = HomeFocusMap(layout: layout(), heroID: nil, gridColumns: 4)
        XCTAssertEqual(map.first, HomeFocusTarget(section: .hero, id: id(1)), "Return plays the picture first")
        var reached: Set<UUID> = []
        var focus: HomeFocusTarget?
        // Down a row, then right to its end, row after row.
        for _ in map.rows.indices {
            focus = map.move(from: focus, focus == nil ? .right : .down)
            reached.insert(try XCTUnwrap(focus).id)
            for _ in 0..<10 { focus = map.move(from: focus, .right); reached.insert(try XCTUnwrap(focus).id) }
            while map.position(of: try XCTUnwrap(focus))?.column != 0 { focus = map.move(from: focus, .left) }
        }
        XCTAssertEqual(reached, Set((1...9).map(id)).subtracting([id(2)]),
                       "Every card; the picture's second video is a page, turned with ← →")
    }

    func testUpAndDownKeepTheColumnAsFarAsTheRowGoes() {
        let map = HomeFocusMap(layout: layout(), heroID: nil, gridColumns: 4)
        XCTAssertEqual(map.move(from: shelf(.recentlyAdded, 4), .down), shelf(.tag("Music"), 9))
        XCTAssertEqual(map.move(from: shelf(.recentlyAdded, 7), .down), shelf(.tag("Music"), 9),
                       "A shorter row: its last card")
        XCTAssertEqual(map.move(from: shelf(.recentlyAdded, 6), .up), HomeFocusTarget(section: .hero, id: id(1)))
        XCTAssertEqual(map.move(from: shelf(.tag("Music"), 8), .up), shelf(.recentlyAdded, 3))
    }

    func testAtAnEdgeFocusStaysPut() {
        let map = HomeFocusMap(layout: layout(), heroID: nil, gridColumns: 4)
        let hero = HomeFocusTarget(section: .hero, id: id(1))
        XCTAssertEqual(map.move(from: hero, .up), hero)
        XCTAssertEqual(map.move(from: shelf(.recentlyAdded, 3), .left), shelf(.recentlyAdded, 3))
        XCTAssertEqual(map.move(from: shelf(.recentlyAdded, 7), .right), shelf(.recentlyAdded, 7))
        XCTAssertEqual(map.move(from: shelf(.tag("Music"), 9), .down), shelf(.tag("Music"), 9))
    }

    func testThePictureIsOneStopForTheVideoItShows() {
        let map = HomeFocusMap(layout: layout(), heroID: id(2), gridColumns: 4)
        XCTAssertEqual(map.rows.first, [HomeFocusTarget(section: .hero, id: id(2))])
        let gone = HomeFocusMap(layout: layout(), heroID: id(42), gridColumns: 4)
        XCTAssertEqual(gone.first?.id, id(1), "A video no longer in the picture: its first")
        XCTAssertEqual(HomeHeroPaging.turn([id(1), id(2), id(3)], from: id(3), forward: true), id(1), "Round the end")
        XCTAssertEqual(HomeHeroPaging.turn([id(1), id(2), id(3)], from: id(1), forward: false), id(3))
        XCTAssertNil(HomeHeroPaging.turn([id(1)], from: id(1), forward: true), "One video: nothing to turn")
    }

    func testTheSmallLibrarysGridMovesByItsColumns() {
        var small = HomeLayout()
        small.hero = [card(1)]
        small.grid = (2...8).map(card)
        let map = HomeFocusMap(layout: small, heroID: nil, gridColumns: 3)
        XCTAssertEqual(map.rows.map { $0.map(\.id) }, [[id(1)], [id(2), id(3), id(4)], [id(5), id(6), id(7)], [id(8)]])
        let grid = { HomeFocusTarget(section: .grid, id: self.id($0)) }
        XCTAssertEqual(map.move(from: grid(3), .down), grid(6), "The card under it")
        XCTAssertEqual(map.move(from: grid(7), .down), grid(8))
        XCTAssertEqual(HomeMetrics.gridColumns(available: 3 * 208 + 2 * 20, spacing: 20), 3)
        XCTAssertEqual(HomeMetrics.gridColumns(available: 3 * 208 + 2 * 20 - 1, spacing: 20), 2)
        XCTAssertEqual(HomeMetrics.gridColumns(available: 100, spacing: 20), 1, "Never no column")
    }

    func testFocusStaysInPlaceWhenThePageChanges() {
        let before = HomeFocusMap(layout: layout(), heroID: nil, gridColumns: 4)
        var changed = layout()
        // Video 5 went (finished, deleted); 4 moved to another row.
        changed.shelves = [
            HomeShelf(kind: .recentlyAdded, cards: [3, 6, 7].map(card)),
            HomeShelf(kind: .tag("Music"), cards: [4, 8, 9].map(card)),
        ]
        let after = HomeFocusMap(layout: changed, heroID: nil, gridColumns: 4)
        XCTAssertEqual(after.resolve(shelf(.recentlyAdded, 3), previous: before), shelf(.recentlyAdded, 3))
        XCTAssertEqual(after.resolve(shelf(.recentlyAdded, 4), previous: before), shelf(.tag("Music"), 4),
                       "The same video on its new row")
        XCTAssertEqual(after.resolve(shelf(.recentlyAdded, 5), previous: before), shelf(.recentlyAdded, 7),
                       "Gone: the card now at its place, as far as the row goes")
        XCTAssertNil(after.resolve(nil, previous: before))
        XCTAssertNil(HomeFocusMap(layout: HomeLayout(), heroID: nil, gridColumns: 4)
            .resolve(shelf(.recentlyAdded, 3), previous: before), "An empty page has no focus")
        XCTAssertEqual(after.target(for: id(9)), shelf(.tag("Music"), 9))

        // Next or a dot clicked while the picture has the keyboard: the
        // picture keeps it, even though video 1 is also on a shelf.
        var turned = layout()
        turned.shelves[0] = HomeShelf(kind: .recentlyAdded, cards: (1...5).map(card))
        let shown = HomeFocusMap(layout: turned, heroID: id(1), gridColumns: 4)
        XCTAssertEqual(HomeFocusMap(layout: turned, heroID: id(2), gridColumns: 4)
            .resolve(HomeFocusTarget(section: .hero, id: id(1)), previous: shown),
            HomeFocusTarget(section: .hero, id: id(2)))
    }

    func testAClickGivesThePageTheKeyboardWithoutARingOrAScroll() {
        let map = HomeFocusMap(layout: layout(), heroID: nil, gridColumns: 4)
        XCTAssertEqual(map.entry(keeping: nil, byClick: false), map.first, "Tab: the picture's Play")
        XCTAssertNil(map.entry(keeping: nil, byClick: true),
                     "A click lower down must not put the ring on the picture and scroll up to it")
        XCTAssertEqual(map.entry(keeping: shelf(.tag("Music"), 9), byClick: true), shelf(.tag("Music"), 9),
                       "Coming back to the page: where focus was")
        XCTAssertEqual(map.entry(keeping: shelf(.tag("Music"), 42), byClick: false), map.first,
                       "A stop no longer on the page is not kept")
        XCTAssertEqual(map.move(from: nil, .down), map.first, "After a click, the first arrow starts at the top")
    }


    func testHomeKeyboardReturnIsOneUseAndBelongsToExactShelf() throws {
        let target = shelf(.recentlyAdded, 4)
        let original = HomeFocusMap(layout: layout(), heroID: nil, gridColumns: 4)
        var navigation = BrowseNavigation()
        navigation.showDetail(target.id, keyboardHomeTarget: target)
        XCTAssertNil(navigation.readyHomeKeyboardReturn, "Detail still owns the keyboard")
        navigation.goBack()
        let receipt = try XCTUnwrap(navigation.readyHomeKeyboardReturn)
        XCTAssertEqual(navigation.takeHomeKeyboardReturn(id: receipt.id, renderedTarget: target, currentHome: original), target)
        XCTAssertNil(navigation.takeHomeKeyboardReturn(id: receipt.id, renderedTarget: target, currentHome: original))

        navigation.showDetail(target.id, keyboardHomeTarget: target)
        navigation.updateStackPath([])
        let movedReceipt = try XCTUnwrap(navigation.readyHomeKeyboardReturn)
        var moved = layout()
        moved.shelves = [HomeShelf(kind: .tag("Music"), cards: [card(4)])]
        let live = HomeFocusMap(layout: moved, heroID: nil, gridColumns: 4)
        XCTAssertNil(navigation.takeHomeKeyboardReturn(id: movedReceipt.id, renderedTarget: target, currentHome: live),
                     "The same video on a different shelf is not the card that opened")
        XCTAssertNil(navigation.readyHomeKeyboardReturn, "A failed exact restoration is still consumed")
    }

    func testPointerCloseSearchAndStaleReceiptCannotTakeTheKeyboard() throws {
        let target = shelf(.recentlyAdded, 4)
        let current = HomeFocusMap(layout: layout(), heroID: nil, gridColumns: 4)
        var navigation = BrowseNavigation()
        navigation.showDetail(target.id)
        navigation.goBack()
        XCTAssertNil(navigation.readyHomeKeyboardReturn, "Pointer and VoiceOver use normal activation")
        navigation.showDetail(target.id, keyboardHomeTarget: target)
        navigation.goBack()
        let stale = try XCTUnwrap(navigation.readyHomeKeyboardReturn)
        navigation.close()
        navigation.showDetail(target.id, keyboardHomeTarget: target)
        navigation.goBack()
        let fresh = try XCTUnwrap(navigation.readyHomeKeyboardReturn)
        XCTAssertNotEqual(stale.id, fresh.id)
        XCTAssertNil(navigation.takeHomeKeyboardReturn(id: stale.id, renderedTarget: target, currentHome: current))
        XCTAssertEqual(navigation.readyHomeKeyboardReturn?.id, fresh.id, "Old callback cannot spend the newer receipt")
        XCTAssertNil(navigation.takeHomeKeyboardReturn(id: fresh.id, renderedTarget: target, currentHome: nil),
                     "Search or another destination does not provide an active Home")
        XCTAssertNil(navigation.readyHomeKeyboardReturn)
    }

    func testInactiveEmptyAndOtherFocusRejectReturnButGridReflowDoesNot() {
        var grid = HomeLayout()
        grid.grid = [card(4), card(5)]
        let compact = HomeFocusMap(layout: grid, heroID: nil, gridColumns: 1)
        let wide = HomeFocusMap(layout: grid, heroID: nil, gridColumns: 5)
        let target = HomeFocusTarget(section: .grid, id: id(4))
        let other = HomeFocusTarget(section: .grid, id: id(5))
        XCTAssertEqual(wide.keyboardTarget(target, ownsKeyboard: true), compact.keyboardTarget(target, ownsKeyboard: true))
        XCTAssertNil(wide.keyboardReturnTarget(target, windowIsActive: false, ownsKeyboard: false, focus: nil))
        XCTAssertNil(wide.keyboardReturnTarget(target, windowIsActive: true, ownsKeyboard: true, focus: other))
        XCTAssertNil(wide.keyboardReturnTarget(target, windowIsActive: true, ownsKeyboard: true, focus: nil))
        XCTAssertEqual(wide.keyboardReturnTarget(target, windowIsActive: true, ownsKeyboard: false, focus: nil), target)
        let empty = HomeFocusMap(layout: HomeLayout(), heroID: nil, gridColumns: 1)
        XCTAssertFalse(empty.acceptsCollectionKeyboard)
        XCTAssertNil(empty.keyboardTarget(target, ownsKeyboard: true))
    }



    // MARK: Click (D1, 12-16)

    func testAClickPlaysAVideoThatPlaysHereAndOpensThePageOfAnyOther() {
        let plays: [EmbeddedPlayback] = [.supported, .softwareDecodable(codec: "av01"), .checking]
        for playback in plays {
            XCTAssertTrue(HomeCardClick.playsAtOnce(primary: .play, playback: playback), "\(playback)")
        }
        // The player would only say it cannot; the page says why and what to do.
        for playback in [EmbeddedPlayback.undecodable(codec: "vp09"), .undecodable(codec: nil), .unavailable] {
            XCTAssertFalse(HomeCardClick.playsAtOnce(primary: .play, playback: playback), "\(playback)")
        }
        // A task on it, a problem or a missing file: its page has the one thing to do.
        let others: [LibraryWorkspaceModel.ItemAction?] = [nil, .start, .pause, .resume, .retry, .locateFile, .login]
        for primary in others {
            XCTAssertFalse(HomeCardClick.playsAtOnce(primary: primary, playback: .supported), "\(String(describing: primary))")
        }
    }

    /// The library's grid, its list and Return follow Home's rule: a
    /// cancelled run's leftover original never opens the player.
    func testEveryWayIntoAVideoFollowsOneRule() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("Sources/Moongate/" + path), encoding: .utf8)
        }
        XCTAssertTrue(try source("Shell/BrowseShell.swift").contains("openPendingAdd(entry) } else { browse.activate(id) }"), "The grid")
        XCTAssertTrue(try source("Browse/CoverList.swift").contains("if !openPending(id) { browse.activate(id) }"), "The list")
        XCTAssertTrue(try source("Presentation/BrowseModel+Grid.swift").contains("activate(id)\n        return true"), "Return")
        XCTAssertTrue(try source("Shell/ActivityButton.swift").contains("browse.activate(card.id)"), "The tasks popover")
    }

    func testAClickIsRoutedByTheShellAndTheCardsPageStaysWithinReach() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("Sources/Moongate/Home/HomeView.swift"), encoding: .utf8)
        let shell = try String(contentsOf: root.appendingPathComponent("Sources/Moongate/Shell/BrowseShell.swift"), encoding: .utf8)
        let model = try String(contentsOf: root.appendingPathComponent("Sources/Moongate/Presentation/BrowseModel.swift"), encoding: .utf8)
        XCTAssertTrue(shell.contains("browse.activate(id, upNext: layout.upNextOrder(containing: id))"), "Up Next is the row")
        XCTAssertTrue(model.contains("if HomeCardClick.playsAtOnce("), "Ready videos play at once")
        XCTAssertTrue(model.contains("open(id, upNext: upNext)"))
        XCTAssertTrue(model.contains("showDetail(id, upNext: upNext, keyboardHomeTarget: keyboardHomeTarget)"),
                      "Anything else opens its page; only a real keyboard origin can supply the receipt")
        XCTAssertTrue(shell.contains("openPendingAdd(entry)"), "A link being added still opens its fix")
        XCTAssertFalse(shell.contains("showNeedsAttention:"), "No Needs Attention button on the page")
        XCTAssertTrue(view.contains("Button(localizer.t(L.Library.viewDetails)) { showDetail(card.id) }"),
                      "VoiceOver reaches the page a click no longer opens")
        XCTAssertTrue(view.contains(".onTapGesture { open(card.id) }"))
        XCTAssertTrue(view.contains("keyboardOpen(focus)"), "The collection Return supplies exactly its focus")
        XCTAssertTrue(shell.contains("browse.open(id, upNext: row)"), "The hero keeps its ordinary direct playback")
    }

    /// What is wired in the views, which unit tests cannot press.
    func testTheHomePageTakesTheKeyboardAsOneStopAndItsFocusIsTheSelection() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("Sources/Moongate/Home/HomeView.swift"), encoding: .utf8)
        let shell = try String(contentsOf: root.appendingPathComponent("Sources/Moongate/Shell/BrowseShell.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains(".focusable(map.acceptsCollectionKeyboard)"), "Only a non-empty collection is a Tab stop")
        let structStart = try XCTUnwrap(view.range(of: "struct HomeView: View {"))
        let structEnd = try XCTUnwrap(view.range(of: "\n}", range: structStart.upperBound..<view.endIndex))
        let home = view[structStart.upperBound..<structEnd.lowerBound]
        let bodyStart = try XCTUnwrap(home.range(of: "var body: some View {"))
        let bodyEnd = try XCTUnwrap(home.range(of: "\n    }", range: bodyStart.upperBound..<home.endIndex))
        let body = home[bodyStart.upperBound..<bodyEnd.lowerBound]
        XCTAssertTrue(body.contains(".onMoveCommand(perform: map.acceptsCollectionKeyboard ? { move($0, in: map) } : nil)"),
                      "An empty Home passes arrows through instead of consuming them")
        let moveStart = try XCTUnwrap(home.range(of: "private func move(_ command: MoveCommandDirection, in map: HomeFocusMap) {"))
        let moveEnd = try XCTUnwrap(home.range(of: "\n    }", range: moveStart.upperBound..<home.endIndex))
        let move = home[moveStart.upperBound..<moveEnd.lowerBound]
        XCTAssertTrue(move.contains("guard hasKeyboard, map.acceptsCollectionKeyboard else { return }"),
                      "The handler must ignore arrows if Home loses keyboard focus before delivery")
        XCTAssertTrue(view.contains(".onKeyPress(.return)"), "Return acts on the focused card as a click does")
        XCTAssertFalse(view.contains("Button { open(card.id) } label: {\n            CoverCell"),
                       "Cards are not buttons, or Tab would stop on every one")
        XCTAssertTrue(view.contains("CoverCell(card: card, isSelected: isFocused"), "The grid's ring shows the focused card")
        XCTAssertTrue(view.contains(".accessibilityAction { open(card.id) }"), "VoiceOver still presses a card")
        XCTAssertTrue(view.contains("L.Library.playFromBeginning"), "Play from Beginning is a VoiceOver action")
        XCTAssertTrue(view.contains("withAnimation(reduceMotion ? nil : .smooth)"), "Reduce Motion: no scrolling animation")
        XCTAssertGreaterThanOrEqual(view.components(separatedBy: ".accessibilityAddTraits(.isHeader)").count - 1, 2,
                                    "Row titles are headings, for the rotor")
        XCTAssertTrue(view.contains("map.entry(keeping: focus, byClick: Self.isClick(NSApp.currentEvent))"),
                      "A click does not move focus to the picture")
        XCTAssertTrue(view.contains("takeKeyboardReturn(receipt.id, renderedTarget, heroID)"),
                      "Returning requires the one-use receipt and exact rendered target")
        XCTAssertTrue(shell.contains("currentHome = HomeFocusMap(layout: homeLayout(browse)"),
                      "The live Home’s membership is checked before returning focus")
        XCTAssertTrue(shell.contains("focusChanged: { selectOnHome($0, browse) }"))
        XCTAssertTrue(shell.contains("guard showsHome, browse.path.isEmpty else { return }"),
                      "A video's page opening over Home keeps the video it opened")
    }
}
