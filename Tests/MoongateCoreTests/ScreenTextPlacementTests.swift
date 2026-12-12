import XCTest
@testable import MoongateCore

final class ScreenTextPlacementTests: XCTestCase {
    private typealias Box = ScreenTextBox
    private typealias Item = ScreenTextDocument.Item

    /// 16:9: a script canvas of 512 × 288, subtitles at the bottom.
    private let layout = SubtitleLayout(aspect: 16.0 / 9.0)
    private let topSubtitles = SubtitleLayout(aspect: 16.0 / 9.0, alignment: SubtitleLayout.topAlignment)

    private func item(
        _ id: String,
        _ box: Box,
        _ translation: String? = "营业中",
        start: Double = 0,
        end: Double = 5,
        original: String = "OPEN",
        decision: ScreenTextDocument.Decision = .shown,
        reason: ScreenTextDocument.Reason = .important,
        importance: Int? = 2,
        vertical: Bool = false
    ) -> Item {
        Item(
            id: id, start: start, end: end, box: box, original: original, translation: translation,
            decision: decision, reason: reason, importance: importance, vertical: vertical
        )
    }

    private func label(_ item: Item, obstacles: [Box] = [], layout: SubtitleLayout? = nil) -> ScreenTextLabel? {
        ScreenTextPlacement.label(for: item, obstacles: obstacles, layout: layout ?? self.layout)
    }

    private let sign = Box(x: 0.2, y: 0.4, width: 0.2, height: 0.05)

    // MARK: Side and anchor

    func testTheLabelGoesToTheRightAtTheHeightOfTheText() throws {
        XCTAssertEqual(layout.playResX, 512)
        let label = try XCTUnwrap(label(item("a", sign)))
        XCTAssertEqual(label.side, .right)
        XCTAssertEqual(label.lines, ["营业中"])
        // 5 % of 288 is 14.4.
        XCTAssertEqual(label.fontSize, 14)
        XCTAssertEqual(label.alignment, 4, "middle-left on the anchor")
        // Gap of 0.4 em: 5.6 of 512 units.
        XCTAssertEqual(label.anchorX, 0.4 + 5.6 / 512, accuracy: 1e-12)
        XCTAssertEqual(label.anchorY, 0.425, accuracy: 1e-12)
        // Three CJK glyphs of 14 plus the outline; one line of 1.25 em plus the outline.
        XCTAssertEqual(label.frame.x, label.anchorX, accuracy: 1e-12)
        XCTAssertEqual(label.frame.width, 44.0 / 512, accuracy: 1e-12)
        XCTAssertEqual(label.frame.height, 19.5 / 288, accuracy: 1e-12)
        XCTAssertEqual(label.frame.midY, 0.425, accuracy: 1e-12)
        XCTAssertEqual(label.start, 0)
        XCTAssertEqual(label.end, 5)
    }

    func testTextOnTheRightHalfGetsItsLabelOnTheLeft() throws {
        let label = try XCTUnwrap(label(item("a", Box(x: 0.6, y: 0.4, width: 0.2, height: 0.05))))
        XCTAssertEqual(label.side, .left)
        XCTAssertEqual(label.alignment, 6, "middle-right on the anchor")
        XCTAssertEqual(label.anchorX, 0.6 - 5.6 / 512, accuracy: 1e-12)
        XCTAssertEqual(label.frame.maxX, label.anchorX, accuracy: 1e-12)

        // A centre at 55 % is not past it.
        XCTAssertEqual(self.label(item("b", Box(x: 0.45, y: 0.4, width: 0.2, height: 0.05)))?.side, .right)
        XCTAssertEqual(self.label(item("c", Box(x: 0.46, y: 0.4, width: 0.2, height: 0.05)))?.side, .left)
    }

    func testSidesAreTriedInOrder() throws {
        let right = Box(x: 0.41, y: 0.38, width: 0.2, height: 0.1)
        let left = Box(x: 0.0, y: 0.38, width: 0.19, height: 0.1)
        let below = Box(x: 0.2, y: 0.47, width: 0.2, height: 0.1)

        XCTAssertEqual(label(item("a", sign), obstacles: [right])?.side, .left)

        let under = try XCTUnwrap(label(item("a", sign), obstacles: [right, left]))
        XCTAssertEqual(under.side, .below)
        XCTAssertEqual(under.alignment, 8, "top-centre on the anchor")
        XCTAssertEqual(under.anchorX, 0.3, accuracy: 1e-12)
        XCTAssertEqual(under.anchorY, 0.45 + 5.6 / 288, accuracy: 1e-12)
        XCTAssertEqual(under.frame.midX, 0.3, accuracy: 1e-12)
        XCTAssertEqual(under.frame.y, under.anchorY, accuracy: 1e-12)

        let over = try XCTUnwrap(label(item("a", sign), obstacles: [right, left, below]))
        XCTAssertEqual(over.side, .above)
        XCTAssertEqual(over.alignment, 2, "bottom-centre on the anchor")
        XCTAssertEqual(over.anchorY, 0.4 - 5.6 / 288, accuracy: 1e-12)
        XCTAssertEqual(over.frame.maxY, over.anchorY, accuracy: 1e-12)
    }

    func testTheLabelNeverLeavesThePicture() {
        // As wide as the picture: no room beside it.
        XCTAssertEqual(label(item("a", Box(x: 0.02, y: 0.4, width: 0.96, height: 0.05)))?.side, .below)
        // At the top edge and as wide as the picture: only below.
        XCTAssertEqual(label(item("b", Box(x: 0.02, y: 0.0, width: 0.96, height: 0.05)))?.side, .below)
        // In the left corner the left side is out; the right is first anyway.
        XCTAssertEqual(label(item("c", Box(x: 0.0, y: 0.3, width: 0.1, height: 0.05)))?.side, .right)
        // On the right edge: left.
        XCTAssertEqual(label(item("d", Box(x: 0.9, y: 0.3, width: 0.1, height: 0.05)))?.side, .left)
    }

    func testTheSubtitleBandIsKeptFree() {
        let low = Box(x: 0.3, y: 0.8, width: 0.2, height: 0.05)
        XCTAssertNil(label(item("a", low)), "the bottom 24 % belongs to the subtitles")
        XCTAssertEqual(label(item("a", low), layout: topSubtitles)?.side, .right)

        let high = Box(x: 0.3, y: 0.1, width: 0.2, height: 0.05)
        XCTAssertEqual(label(item("b", high))?.side, .right)
        XCTAssertNil(label(item("b", high), layout: topSubtitles))

        // Just above the band the label still fits beside the text, not below it.
        let edge = Box(x: 0.3, y: 0.68, width: 0.2, height: 0.05)
        XCTAssertEqual(label(item("c", edge))?.side, .right)
        XCTAssertEqual(label(item("c", edge), obstacles: [Box(x: 0, y: 0.6, width: 0.29, height: 0.2), Box(x: 0.51, y: 0.6, width: 0.49, height: 0.2)])?.side, .above)
    }

    // MARK: Size and lines

    func testSizeFollowsTheTextWithinLimits() {
        let size = { (height: Double, original: String) in
            ScreenTextPlacement.fontSize(
                for: self.item("a", Box(x: 0.1, y: 0.1, width: 0.3, height: height), original: original),
                layout: self.layout, constants: .standard
            )
        }
        XCTAssertEqual(size(0.05, "OPEN"), 14)
        XCTAssertEqual(size(0.01, "OPEN"), 9, "never under 9")
        XCTAssertEqual(size(0.2, "OPEN"), 20, "never over 20")
        XCTAssertEqual(size(0.1, "OPEN\nDAILY"), 14, "per line of a block")
    }

    func testALongTranslationWrapsToTwoLinesBeforeChangingSide() throws {
        let wide = Box(x: 0.1, y: 0.4, width: 0.3, height: 0.07)
        let text = "这是一段比较长的翻译文字"
        XCTAssertEqual(text.count, 12)
        XCTAssertEqual(label(item("a", wide, text))?.lines, [text], "one line while it fits")

        // The right 20 % is taken: one line of 12 glyphs no longer fits there.
        let wall = Box(x: 0.8, y: 0, width: 0.2, height: 1)
        let wrapped = try XCTUnwrap(label(item("a", wide, text), obstacles: [wall]))
        XCTAssertEqual(wrapped.side, .right)
        XCTAssertEqual(wrapped.fontSize, 20)
        XCTAssertEqual(wrapped.lines, ["这是一段比较", "长的翻译文字"])
        XCTAssertEqual(wrapped.frame.width, 122.0 / 512, accuracy: 1e-12)
        XCTAssertEqual(wrapped.frame.height, 52.0 / 288, accuracy: 1e-12)
        XCTAssertEqual(wrapped.frame.midY, wide.midY, accuracy: 1e-12)
    }

    func testTheLabelShrinksWhenNoSideHasRoom() throws {
        let wide = Box(x: 0.1, y: 0.4, width: 0.3, height: 0.07)
        let obstacles = [
            Box(x: 0.52, y: 0, width: 0.48, height: 1),
            Box(x: 0, y: 0.5, width: 1, height: 0.1),
            Box(x: 0, y: 0.25, width: 1, height: 0.1),
        ]
        let label = try XCTUnwrap(label(item("a", wide), obstacles: obstacles))
        XCTAssertEqual(label.side, .right)
        // 0.4 + (3.4 × size + 2) / 512 has to stay under 0.52.
        XCTAssertEqual(label.fontSize, 17)
        XCTAssertLessThanOrEqual(label.frame.maxX, 0.52)
    }

    func testNoPlaceEvenAtTheSmallestSize() {
        let boxedIn = [
            Box(x: 0.41, y: 0, width: 0.59, height: 1),
            Box(x: 0, y: 0, width: 0.19, height: 1),
            Box(x: 0, y: 0.46, width: 1, height: 0.2),
            Box(x: 0, y: 0.2, width: 1, height: 0.19),
        ]
        XCTAssertNil(label(item("a", sign), obstacles: boxedIn))
        XCTAssertNil(label(item("a", sign, nil)))
        XCTAssertNil(label(item("a", sign, "  \n ")))
    }

    func testLatinTextIsNarrowerAndWrapsAtWords() throws {
        XCTAssertEqual(ScreenTextPlacement.textWidth("营业中", constants: .standard), 3)
        XCTAssertEqual(ScreenTextPlacement.textWidth("Open", constants: .standard), 2.2, accuracy: 1e-12)
        XCTAssertEqual(ScreenTextPlacement.textWidth("营业中，OK", constants: .standard), 5.1, accuracy: 1e-12)
        XCTAssertEqual(ScreenTextPlacement.twoLines("Grand opening this weekend"), ["Grand opening", "this weekend"])
        XCTAssertNil(ScreenTextPlacement.twoLines("营业中"), "too short to break")
        XCTAssertNil(ScreenTextPlacement.twoLines("Open"))
    }

    func testMoreThanTwoLinesAreJoined() {
        XCTAssertEqual(ScreenTextPlacement.translationLines("第一行\n第二行"), ["第一行", "第二行"])
        XCTAssertEqual(ScreenTextPlacement.translationLines("第一行\n第二行\n\n第三行"), ["第一行第二行第三行"])
        XCTAssertEqual(ScreenTextPlacement.translationLines("one\ntwo\r\nthree"), ["one two three"])
        XCTAssertEqual(label(item("a", sign, "第一行\n第二行"))?.lines, ["第一行", "第二行"])
    }

    func testVerticalTextIsSizedFromItsWidthAndAnchoredAtItsTop() throws {
        let column = Box(x: 0.5, y: 0.2, width: 0.03, height: 0.4)
        let vertical = item("a", column, original: "営業中", vertical: true)
        let right = try XCTUnwrap(label(vertical))
        // 3 % of 512 is 15.36; the height (40 % of 288) would have given 20.
        XCTAssertEqual(right.fontSize, 15)
        XCTAssertEqual(right.side, .right)
        XCTAssertEqual(right.alignment, 7, "top-left on the anchor")
        XCTAssertEqual(right.anchorY, 0.2, accuracy: 1e-12)
        XCTAssertEqual(right.frame.y, 0.2, accuracy: 1e-12)

        let left = try XCTUnwrap(label(vertical, obstacles: [Box(x: 0.54, y: 0, width: 0.2, height: 1)]))
        XCTAssertEqual(left.side, .left)
        XCTAssertEqual(left.alignment, 9, "top-right on the anchor")
        XCTAssertEqual(left.frame.y, 0.2, accuracy: 1e-12)
        XCTAssertEqual(left.frame.maxX, left.anchorX, accuracy: 1e-12)
    }

    // MARK: Plan

    func testOtherTextsOnScreenAtThatTimeAreInTheWay() {
        let beside = Box(x: 0.41, y: 0.38, width: 0.2, height: 0.1)
        let hiddenNow = item("h", beside, nil, start: 2, end: 3, decision: .hidden, reason: .tooSmall)
        let hiddenLater = item("h", beside, nil, start: 10, end: 12, decision: .hidden, reason: .tooSmall)

        let blocked = ScreenTextPlacement.plan(items: [item("a", sign), hiddenNow], layout: layout)
        XCTAssertEqual(blocked.labels.map(\.side), [.left], "a hidden text is still in the picture")
        XCTAssertEqual(blocked.items[0].placement, .left)
        XCTAssertEqual(blocked.items[1], hiddenNow, "and stays as it was")

        let free = ScreenTextPlacement.plan(items: [item("a", sign), hiddenLater], layout: layout)
        XCTAssertEqual(free.labels.map(\.side), [.right])
    }

    func testLabelsDoNotCoverEachOther() {
        let first = item("a", sign)
        let second = item("b", Box(x: 0.2, y: 0.46, width: 0.2, height: 0.05))
        let plan = ScreenTextPlacement.plan(items: [first, second], layout: layout)
        XCTAssertEqual(plan.labels.map(\.itemID), ["a", "b"])
        XCTAssertEqual(plan.labels.map(\.side), [.right, .left])
        XCTAssertFalse(plan.labels[0].frame.intersects(plan.labels[1].frame))
    }

    func testAnItemWithoutRoomIsHiddenWithTheReason() {
        let low = item("a", Box(x: 0.3, y: 0.8, width: 0.2, height: 0.05))
        let plan = ScreenTextPlacement.plan(items: [low, item("b", sign)], layout: layout)
        XCTAssertEqual(plan.items[0].decision, .hidden)
        XCTAssertEqual(plan.items[0].reason, .noRoom)
        XCTAssertNil(plan.items[0].placement)
        XCTAssertEqual(plan.items[1].decision, .shown)
        XCTAssertEqual(plan.items[1].reason, .important)
        XCTAssertEqual(plan.labels.map(\.itemID), ["b"])
    }

    func testAtMostThreeLabelsAtOnceTheMostImportantFirst() {
        let rows = [0.05, 0.2, 0.35, 0.5]
        let items = [
            item("low", Box(x: 0.2, y: rows[0], width: 0.2, height: 0.05), importance: 1),
            item("top", Box(x: 0.2, y: rows[1], width: 0.2, height: 0.05), importance: 3),
            item("mid", Box(x: 0.2, y: rows[2], width: 0.2, height: 0.05), importance: 2),
            item("unrated", Box(x: 0.2, y: rows[3], width: 0.2, height: 0.05), importance: nil),
            item("mid2", Box(x: 0.6, y: rows[1], width: 0.2, height: 0.05), end: 6, importance: 2),
        ]
        let plan = ScreenTextPlacement.plan(items: items, layout: layout)
        XCTAssertEqual(Set(plan.labels.map(\.itemID)), ["top", "mid2", "mid"], "of two equally important, the longer one")
        XCTAssertEqual(plan.items.map(\.decision), [.hidden, .shown, .shown, .hidden, .shown])
        XCTAssertEqual(plan.items[0].reason, .capExceeded)
        XCTAssertEqual(plan.items[3].reason, .capExceeded)
        XCTAssertEqual(plan.labels(at: 2).count, 3)
        XCTAssertEqual(plan.labels(at: 5.5).map(\.itemID), ["mid2"])
        XCTAssertEqual(plan.labels(at: 6).count, 0)
    }

    func testTheLimitAtOnceLooksAtEveryMomentOfTheItem() {
        // Three short ones in the middle of a long one that ranks last.
        let long = item("long", Box(x: 0.2, y: 0.05, width: 0.2, height: 0.05), start: 0, end: 30, importance: 1)
        let short = (0..<3).map {
            item("s\($0)", Box(x: 0.2, y: 0.2 + 0.15 * Double($0), width: 0.2, height: 0.05), start: 10, end: 12, importance: 3)
        }
        let plan = ScreenTextPlacement.plan(items: [long] + short, layout: layout)
        XCTAssertEqual(plan.items[0].reason, .capExceeded)
        XCTAssertEqual(plan.labels.count, 3)

        // With only two in its way it stays.
        let fewer = ScreenTextPlacement.plan(items: [long] + short.dropLast(), layout: layout)
        XCTAssertEqual(fewer.labels.count, 3)
    }

    func testAtMostEightLabelsAMinute() {
        // Ten texts, one every 5 seconds, then one a minute later.
        var items = (0..<10).map { item("i\($0)", sign, start: Double($0) * 5, end: Double($0) * 5 + 3) }
        items.append(item("later", sign, start: 100, end: 103))
        let plan = ScreenTextPlacement.plan(items: items, layout: layout)
        XCTAssertEqual(plan.labels.map(\.itemID), (0..<8).map { "i\($0)" } + ["later"])
        XCTAssertEqual(plan.items[8].reason, .capExceeded)
        XCTAssertEqual(plan.items[9].reason, .capExceeded)

        // The window slides: the ninth may start once the first is a minute old.
        var spaced = (0..<8).map { item("i\($0)", sign, start: Double($0) * 5, end: Double($0) * 5 + 3) }
        spaced.append(item("early", sign, start: 59, end: 62))
        spaced.append(item("on time", sign, start: 64, end: 67))
        let sliding = ScreenTextPlacement.plan(items: spaced, layout: layout)
        XCTAssertEqual(sliding.items[8].reason, .capExceeded)
        XCTAssertEqual(sliding.items[9].decision, .shown)
    }

    func testOnlyShownItemsWithATranslationAreConsidered() {
        let items = [
            item("hidden", sign, decision: .hidden, reason: .decorative),
            item("userHidden", sign, start: 10, end: 15, decision: .hidden, reason: .userHidden),
            item("untranslated", sign, nil, start: 20, end: 25),
            item("shown", sign, start: 30, end: 35),
        ]
        let plan = ScreenTextPlacement.plan(items: items, layout: layout)
        XCTAssertEqual(plan.labels.map(\.itemID), ["shown"])
        XCTAssertEqual(Array(plan.items.prefix(3)), Array(items.prefix(3)))
        XCTAssertEqual(plan.items[3].placement, .right)
    }

    func testPlanningAgainGivesTheSameResultAndFreesWhatWasHeldBack() {
        let rows = [0.05, 0.2, 0.35, 0.5]
        let items = rows.enumerated().map {
            item("i\($0.offset)", Box(x: 0.2, y: $0.element, width: 0.2, height: 0.05), importance: 3 - min($0.offset, 2))
        } + [item("low", Box(x: 0.3, y: 0.8, width: 0.2, height: 0.05), start: 50, end: 55)]
        let plan = ScreenTextPlacement.plan(items: items, layout: layout)
        XCTAssertEqual(plan.items.map(\.reason), [.important, .important, .important, .capExceeded, .noRoom])
        XCTAssertEqual(ScreenTextPlacement.plan(items: plan.items, layout: layout), plan)

        // The person hides one: the one held back takes its place.
        var edited = plan.items
        edited[0].decision = .hidden
        edited[0].reason = .userHidden
        edited[0].userEdited = true
        let again = ScreenTextPlacement.plan(items: edited, layout: layout)
        XCTAssertEqual(again.items.map(\.decision), [.hidden, .shown, .shown, .shown, .hidden])
        XCTAssertEqual(again.items[0].reason, .userHidden)
        XCTAssertEqual(again.items[3].reason, .important)
        XCTAssertEqual(again.items[3].placement, .right)

        // With subtitles at the top, the low one has room again.
        let moved = ScreenTextPlacement.plan(items: plan.items, layout: topSubtitles)
        XCTAssertEqual(moved.items[4].decision, .shown)
    }
}
