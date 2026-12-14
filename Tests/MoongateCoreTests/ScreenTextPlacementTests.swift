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

    func testWithoutKnownSubtitlesTheWholeBandStaysFree() {
        let band = ScreenTextPlacement.subtitleBand(layout: layout, constants: .standard)
        XCTAssertEqual(band.x, 0)
        XCTAssertEqual(band.y, 0.76, accuracy: 1e-12)
        XCTAssertEqual(band.width, 1)
        XCTAssertEqual(band.height, 0.24, accuracy: 1e-12)
        XCTAssertEqual(ScreenTextPlacement.subtitleBand(layout: topSubtitles, constants: .standard).y, 0)
        XCTAssertNil(label(item("a", Box(x: 0.05, y: 0.925, width: 0.08, height: 0.03), "来源：Meta")))
    }

    func testTheSubtitleLinesTakeTheRoomTheyAreDrawnIn() {
        // A bilingual cue at the bottom: the translation (13 units) above the
        // original (10 units), centred, from 20 units above the bottom.
        let boxes = ScreenTextPlacement.subtitleBoxes(
            .roles(translation: "我们，AI正在失控", original: "us that AI is getting out of control."),
            layout: layout
        )
        XCTAssertEqual(boxes.count, 2)
        let original = boxes[0]
        let translation = boxes[1]
        // 37 Latin glyphs of 5.5 plus the outline and 0.3 em on each side.
        XCTAssertEqual(original.width, (37 * 5.5 + 2 + 6) / 512, accuracy: 1e-9)
        XCTAssertEqual(original.midX, 0.5, accuracy: 1e-12)
        XCTAssertEqual(original.maxY, (288 - 20 + 3) / 288, accuracy: 1e-9)
        XCTAssertEqual(original.height, (10 + 2 + 6) / 288, accuracy: 1e-9)
        XCTAssertEqual(translation.width, (8.1 * 13 + 2 + 7.8) / 512, accuracy: 1e-9, "seven wide glyphs and two Latin ones")
        XCTAssertLessThan(translation.y, original.y)
        XCTAssertEqual(translation.maxY, (288 - 20 - 12 + 3.9) / 288, accuracy: 1e-9)

        // At the top they stack down from the margin, the translation first.
        let top = ScreenTextPlacement.subtitleBoxes(.roles(translation: "我们", original: "us"), layout: topSubtitles)
        XCTAssertEqual(top[0].y, (20 - 3.9) / 288, accuracy: 1e-9)
        XCTAssertLessThan(top[0].y, top[1].y)
        // A burned file says the roles by its lines.
        XCTAssertEqual(
            ScreenTextPlacement.subtitleBoxes(.burned("我们，AI正在失控\nus that AI is getting out of control."), layout: layout),
            boxes
        )
    }

    func testACornerCaptionBesideShortSubtitlesGetsALabelAndBesideLongOnesNone() throws {
        let caption = item("a", Box(x: 0.05, y: 0.925, width: 0.08, height: 0.03), "来源：Meta", start: 10, end: 13)
        let short = ScreenTextPlacement.Subtitle(
            start: 9, end: 12, text: .burned("我们，AI正在失控\nus that AI is getting out of control.")
        )
        let beside = try XCTUnwrap(ScreenTextPlacement.plan(items: [caption], layout: layout, subtitles: [short]).labels.first)
        XCTAssertEqual(beside.side, .right)
        for box in ScreenTextPlacement.subtitleBoxes(short.text, layout: layout) {
            XCTAssertFalse(beside.frame.intersects(box))
        }

        // An English line of 86 letters reaches the corner: the label would cover it.
        let long = ScreenTextPlacement.Subtitle(
            start: 12, end: 15,
            text: .burned("我们一次又一次地问同一个问题\nand that is the reason why we keep asking the same question over and over again today")
        )
        let crowded = ScreenTextPlacement.plan(items: [caption], layout: layout, subtitles: [short, long])
        XCTAssertTrue(crowded.labels.isEmpty)
        XCTAssertEqual(crowded.items[0].reason, .noRoom)
        // Before and after the cue it is free again; no subtitles at all, free too.
        XCTAssertEqual(ScreenTextPlacement.plan(items: [caption], layout: layout, subtitles: [long.shifted(by: 10)]).labels.count, 1)
        XCTAssertEqual(ScreenTextPlacement.plan(items: [caption], layout: layout, subtitles: []).labels.count, 1)

        // A larger subtitle size takes more of the corner.
        let large = SubtitleLayout(aspect: 16.0 / 9.0, fontScale: 1.6)
        let bigger = ScreenTextPlacement.plan(items: [caption], layout: large, subtitles: [short])
        for label in bigger.labels {
            for box in ScreenTextPlacement.subtitleBoxes(short.text, layout: large) {
                XCTAssertFalse(label.frame.intersects(box), "large subtitles")
            }
        }
    }

    func testAVerticalVideosSubtitlesKeepTheirWholeWidth() {
        // 9:16: a Chinese line wraps close to the full width.
        let tall = SubtitleLayout(aspect: 9.0 / 16.0)
        let cue = ScreenTextPlacement.Subtitle(
            start: 0, end: 5, text: .burned("这是自从去年以来最大的一次发布而且是他")
        )
        let boxes = ScreenTextPlacement.subtitleBoxes(cue.text, layout: tall)
        XCTAssertEqual(boxes.count, 1, "19 glyphs fit one line")
        XCTAssertGreaterThan(boxes[0].width, 0.9)
        let caption = item("a", Box(x: 0.04, y: 0.9, width: 0.15, height: 0.02), "来源：Meta")
        let plan = ScreenTextPlacement.plan(items: [caption], layout: tall, subtitles: [cue])
        for label in plan.labels {
            for box in boxes { XCTAssertFalse(label.frame.intersects(box), "\(label.side) covers the subtitle") }
        }
    }

    func testAboveAndBelowLineUpWithTheOuterEdgeWhenCentredDoesNotFit() throws {
        // A wide caption reaching into subtitles that take the middle half:
        // its label (8 glyphs of 9, 0.1445 of the width, or two lines of
        // 0.09) fits neither beside it nor centred above it without reaching
        // them, from 0.25. Lined up with the caption's left edge it does.
        let middle = [Box(x: 0.25, y: 0.76, width: 0.5, height: 0.24)]
        let middleTop = [Box(x: 0.25, y: 0, width: 0.5, height: 0.24)]
        func label(_ item: Item, obstacles: [Box] = [], layout: SubtitleLayout? = nil) -> ScreenTextLabel? {
            let layout = layout ?? self.layout
            return ScreenTextPlacement.label(
                for: item, obstacles: obstacles, layout: layout,
                subtitleRoom: layout.alignment == SubtitleLayout.topAlignment ? middleTop : middle
            )
        }
        let caption = Box(x: 0.03, y: 0.925, width: 0.36, height: 0.026)
        let centred = try XCTUnwrap(label(item("w", Box(x: 0.05, y: 0.4, width: 0.16, height: 0.026), "来源：周六夜现场"),
                                          obstacles: [Box(x: 0, y: 0.35, width: 0.05, height: 0.1), Box(x: 0.21, y: 0.35, width: 0.5, height: 0.1)]))
        XCTAssertEqual(centred.alignment, 8, "centred first, where that fits")
        let over = try XCTUnwrap(label(item("a", caption, "来源：周六夜现场")))
        XCTAssertEqual(over.side, .above)
        XCTAssertEqual(over.alignment, 1, "bottom-left on the anchor")
        XCTAssertEqual(over.anchorX, 0.03, accuracy: 1e-12)
        XCTAssertEqual(over.frame.x, 0.03, accuracy: 1e-12)
        XCTAssertLessThanOrEqual(over.frame.maxX, 0.25)
        XCTAssertLessThanOrEqual(over.frame.maxY, caption.y)

        // On the right the label lines up with the right edge.
        let right = Box(x: 0.61, y: 0.925, width: 0.36, height: 0.026)
        let mirrored = try XCTUnwrap(label(item("b", right, "来源：周六夜现场")))
        XCTAssertEqual(mirrored.side, .above)
        XCTAssertEqual(mirrored.alignment, 3, "bottom-right on the anchor")
        XCTAssertEqual(mirrored.frame.maxX, right.maxX, accuracy: 1e-12)
        XCTAssertGreaterThanOrEqual(mirrored.frame.x, 0.75)

        // Below, at the top of the picture with subtitles at the top.
        let high = Box(x: 0.03, y: 0.02, width: 0.36, height: 0.026)
        let under = try XCTUnwrap(label(item("c", high, "来源：周六夜现场"), layout: topSubtitles))
        XCTAssertEqual(under.side, .below)
        XCTAssertEqual(under.alignment, 7, "top-left on the anchor")
        XCTAssertEqual(under.frame.x, 0.03, accuracy: 1e-12)
    }

    func testPiecesOfTheSameLineAreOneText() throws {
        // "* SOURCE: THE ECO" and "IOMIS" were read apart: the label goes beside both.
        let first = Box(x: 0.05, y: 0.926, width: 0.096, height: 0.029)
        let piece = Box(x: 0.15, y: 0.93, width: 0.027, height: 0.019)
        XCTAssertTrue(ScreenTextPlacement.isPiece(piece, of: first))
        XCTAssertFalse(ScreenTextPlacement.isPiece(Box(x: 0.05, y: 0.85, width: 0.1, height: 0.029), of: first), "another line")
        XCTAssertFalse(ScreenTextPlacement.isPiece(Box(x: 0.3, y: 0.926, width: 0.1, height: 0.029), of: first), "far along the line")
        XCTAssertFalse(ScreenTextPlacement.isPiece(Box(x: 0.15, y: 0.9, width: 0.1, height: 0.08), of: first), "a taller text beside it")

        let line = Box(x: 0.05, y: 0.5, width: 0.096, height: 0.029)
        let rest = Box(x: 0.15, y: 0.504, width: 0.027, height: 0.019)
        let alone = try XCTUnwrap(label(item("a", line, "经济学人"), obstacles: [rest]))
        XCTAssertNotEqual(alone.side, .right, "as an obstacle the piece blocks the right")

        let label = try XCTUnwrap(ScreenTextPlacement.label(for: item("a", line, "经济学人"), obstacles: [], pieces: [rest], layout: layout))
        XCTAssertEqual(label.side, .right)
        XCTAssertGreaterThanOrEqual(label.frame.x, rest.maxX, "beside the whole text")
        XCTAssertFalse(label.frame.intersects(rest))
    }

    /// The boxes and subtitles of a real check (a talk-show style news
    /// video, 2026-12-13): the four "SOURCE:" captions in the lower-left
    /// corner were rated worth showing and all ended with `noRoom`, because
    /// the subtitle band took the whole width of the bottom quarter. Beside
    /// the subtitle lines actually on screen, three have room (one in two
    /// lines above the caption, left of a long subtitle line); the fourth
    /// sits under subtitle lines that reach the corner.
    func testSourceCaptionsInTheLowerCornerOfARealVideoGetLabels() {
        typealias Row = (String, Double, Double, Box, String, String?, ScreenTextDocument.Decision, ScreenTextDocument.Reason, Int?)
        let rows: [Row] = [
            ("t6", 6, 19, Box(x: 0.8393, y: 0.8940, width: 0.1148, height: 0.0570), "HUGE*", nil, .hidden, .decorative, 0),
            ("t13", 8, 9, Box(x: 0.3687, y: 0.7259, width: 0.0583, height: 0.0185), "sorkout re", nil, .hidden, .tooShort, nil),
            ("t14", 8, 11, Box(x: 0.0476, y: 0.9253, width: 0.0860, height: 0.0286), "* SOURCE: META", "来源：Meta", .hidden, .noRoom, 2),
            ("t15", 8.5, 9, Box(x: 0.4600, y: 0.8214, width: 0.0780, height: 0.0388), "Noodles.", nil, .hidden, .tooShort, nil),
            ("t16", 9, 9, Box(x: 0.0893, y: 0.2920, width: 0.1672, height: 0.0447), "nz Spa day booked", nil, .hidden, .tooShort, nil),
            ("t17", 10.5, 10.5, Box(x: 0.5502, y: 0.2648, width: 0.0698, height: 0.1045), "Stich online", nil, .hidden, .tooShort, nil),
            ("t18", 10.5, 10.5, Box(x: 0.2617, y: 0.4107, width: 0.3869, height: 0.5893), "Send daily digest", nil, .hidden, .tooShort, nil),
            ("t46", 20.5, 24, Box(x: 0.8385, y: 0.8885, width: 0.1179, height: 0.0675), "HUGE*", nil, .hidden, .decorative, 0),
            ("t48", 22, 23.5, Box(x: 0.5025, y: 0.1711, width: 0.1137, height: 0.0602), "O O Discuss", nil, .hidden, .decorative, 0),
            ("t50", 22, 24, Box(x: 0.0496, y: 0.9255, width: 0.0820, height: 0.0268), "* SOURCE: META", "来源：Meta", .hidden, .noRoom, 2),
            ("t51", 22.5, 22.5, Box(x: 0.5016, y: 0.2732, width: 0.2780, height: 0.2297), "Super Graphics", nil, .hidden, .tooShort, nil),
            ("t52", 23.5, 24, Box(x: 0.3601, y: 0.3280, width: 0.4924, height: 0.1505), "Muse makes you money.", nil, .hidden, .tooShort, nil),
            ("t54", 27, 84, Box(x: 0.8375, y: 0.8954, width: 0.1147, height: 0.0566), "HUGE*", nil, .hidden, .moving, nil),
            ("t78", 46, 47.5, Box(x: 0.0496, y: 0.9255, width: 0.0964, height: 0.0288), "* SOURCE: THE ECO", "来源：经济学人", .hidden, .noRoom, 2),
            ("t79", 46, 47.5, Box(x: 0.1500, y: 0.9296, width: 0.0271, height: 0.0185), "IOMIS", nil, .hidden, .tooSmall, nil),
            ("t80", 48, 50, Box(x: 0.0498, y: 0.9257, width: 0.1607, height: 0.0260), "* SOURCE: SATURDAY NIGHT LIVE", "来源：周六夜现场", .hidden, .noRoom, 2),
        ]
        let items = rows.map {
            item($0.0, $0.3, $0.5, start: $0.1, end: $0.2, original: $0.4, decision: $0.6, reason: $0.7, importance: $0.8)
        }
        let subtitles = [
            (8.16, 13.07, "“22天500万下载量。”“超越ChatGPT。”而且是他打造的\nmillion downloads in 22 days.\"\n\"Surpassing ChatGPT\" And he built it."),
            (19.15, 23.38, "“这是一款AI智能体”“为日常生活而打造。”“我们相信Muse\n\"It's an AI agent\" \"Built for everyday\nlife.\" \"We believe that Muse will"),
            (23.38, 26.499, "能帮你赚钱。”“有人让Muse帮忙规划\nmake you money.\" \"One guy had Muse\nhelp plan a weekend away with his"),
            (44.549, 47.969, "我们，AI正在失控\nus that AI is getting out of control."),
            (47.969, 49.889, "我呼吁你们也呼吁我停下来\nAnd I urge you to urge me to stop."),
        ].map { ScreenTextPlacement.Subtitle(start: $0.0, end: $0.1, text: .burned($0.2)) }

        let captions: Set = ["t14", "t50", "t78", "t80"]
        // Without subtitles on screen, every caption has room in the corner.
        let free = ScreenTextPlacement.plan(items: items, layout: layout, subtitles: [])
        XCTAssertEqual(Set(free.labels.map(\.itemID)), captions)

        let plan = ScreenTextPlacement.plan(items: items, layout: layout, subtitles: subtitles)
        XCTAssertEqual(Set(plan.labels.map(\.itemID)), ["t14", "t78", "t80"])
        XCTAssertEqual(plan.items.first { $0.id == "t50" }?.reason, .noRoom)
        for label in plan.labels {
            let own = items.first { $0.id == label.itemID }!
            XCTAssertEqual(plan.items.first { $0.id == label.itemID }?.reason, .important)
            XCTAssertGreaterThanOrEqual(label.frame.x, 0)
            XCTAssertLessThanOrEqual(label.frame.maxX, 1)
            XCTAssertLessThanOrEqual(label.frame.maxY, 1)
            XCTAssertEqual(label.fontSize, ScreenTextConstants.standard.minimumLabelSize, "as small as the caption")
            for other in items where other.id != own.id && other.start < own.end && own.start < other.end {
                XCTAssertFalse(label.frame.intersects(other.box), "\(label.itemID) covers \(other.id)")
            }
            for cue in subtitles where cue.start < own.end && own.start < cue.end {
                for box in ScreenTextPlacement.subtitleBoxes(cue.text, layout: layout) {
                    XCTAssertFalse(label.frame.intersects(box), "\(label.itemID) covers the subtitle at \(cue.start)")
                }
            }
        }
        XCTAssertEqual(plan.items.filter(\.isShown).count, 3)
        XCTAssertEqual(ScreenTextPlacement.plan(items: plan.items, layout: layout, subtitles: subtitles), plan)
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

    func testWhatThePersonShowedIsPlacedBeforeWhatWasPicked() {
        // Three texts across the picture, at once, with long translations: a
        // label fits below and one above, not a third.
        let wide = Box(x: 0.02, y: 0.4, width: 0.96, height: 0.05)
        let long = { (character: Character) in String(repeating: character, count: 40) }
        var mine = item("mine", wide, long("我"), end: 20, decision: .shown, reason: .userShown, importance: 1)
        mine.userEdited = true
        let items = [
            item("a", wide, long("甲"), end: 20, importance: 3), item("b", wide, long("乙"), end: 20, importance: 3), mine,
        ]
        let picked = [items[0], items[1], item("c", wide, long("丙"), end: 20, importance: 3)]
        XCTAssertEqual(ScreenTextPlacement.plan(items: picked, layout: layout).labels.count, 2, "room for two")
        let plan = ScreenTextPlacement.plan(items: items, layout: layout)
        XCTAssertTrue(plan.labels.map(\.itemID).contains("mine"))
        XCTAssertEqual(plan.items[2].decision, .shown)
        XCTAssertEqual(plan.items[2].reason, .userShown)
        XCTAssertEqual(plan.labels.count, 2)
        XCTAssertEqual(ScreenTextPlacement.plan(items: plan.items, layout: layout), plan)
    }

    func testTheLimitsDoNotTakeOutWhatThePersonShowed() {
        let rows = [0.05, 0.2, 0.35, 0.5]
        var items = rows.enumerated().map {
            item("i\($0.offset)", Box(x: 0.2, y: $0.element, width: 0.2, height: 0.05), importance: 3)
        }
        // A fourth at once, and a ninth within the minute, both the person's.
        items[3].reason = .userShown
        items[3].importance = 1
        items[3].userEdited = true
        let atOnce = ScreenTextPlacement.plan(items: items, layout: layout)
        XCTAssertEqual(atOnce.items[3].reason, .userShown)
        XCTAssertTrue(atOnce.labels.map(\.itemID).contains("i3"))
        XCTAssertEqual(atOnce.items.filter { $0.reason == .capExceeded }.count, 1, "one picked text makes room")

        var minute = (0..<9).map { item("m\($0)", sign, start: Double($0) * 5, end: Double($0) * 5 + 3) }
        minute[8].reason = .userShown
        minute[8].userEdited = true
        let perMinute = ScreenTextPlacement.plan(items: minute, layout: layout)
        XCTAssertEqual(perMinute.items[8].reason, .userShown)
        XCTAssertTrue(perMinute.labels.map(\.itemID).contains("m8"))
    }

    func testThePersonsOwnTextsGoPastTheLimits() {
        let constants = ScreenTextConstants.standard
        XCTAssertEqual(constants.maximumSimultaneousLabels, 3)
        XCTAssertEqual(constants.maximumLabelsPerMinute, 8)
        let mine = { (item: Item) -> Item in
            var item = item
            item.reason = .userShown
            item.userEdited = true
            return item
        }
        // Four at once, with room for each: one more than may be on screen.
        let atOnce = [0.05, 0.2, 0.35, 0.5].enumerated().map {
            item("i\($0.offset)", Box(x: 0.2, y: $0.element, width: 0.2, height: 0.05), importance: 3)
        }
        // Nine within a minute: one more than a minute may hold.
        let inAMinute = (0..<9).map { item("m\($0)", sign, start: Double($0) * 5, end: Double($0) * 5 + 3) }

        for (picked, limit) in [(atOnce, "at once"), (inAMinute, "per minute")] {
            let theirs = ScreenTextPlacement.plan(items: picked.map(mine), layout: layout)
            XCTAssertEqual(theirs.items.filter { $0.reason == .capExceeded }.count, 0, limit)
            XCTAssertEqual(theirs.items.map(\.reason), Array(repeating: .userShown, count: picked.count), limit)
            XCTAssertEqual(theirs.labels.map(\.itemID).sorted(), picked.map(\.id).sorted(), limit)

            // The same texts picked by the selection: one is held back.
            let chosen = ScreenTextPlacement.plan(items: picked, layout: layout)
            XCTAssertEqual(chosen.items.filter { $0.reason == .capExceeded }.count, 1, limit)
            XCTAssertEqual(chosen.labels.count, picked.count - 1, limit)
        }
    }

    func testAShownItemWithoutATranslationIsNotShown() {
        let items = [
            item("none", sign, nil),
            item("empty", sign, "", start: 10, end: 15),
            item("blank", sign, " \n ", start: 20, end: 25, reason: .userShown),
            item("control", sign, "\u{0007}", start: 30, end: 35),
            item("shown", sign, start: 40, end: 45),
        ]
        let plan = ScreenTextPlacement.plan(items: items, layout: layout)
        XCTAssertEqual(plan.labels.map(\.itemID), ["shown"])
        XCTAssertEqual(plan.items.map(\.decision), [.hidden, .hidden, .hidden, .hidden, .shown])
        XCTAssertEqual(plan.items.prefix(4).map(\.reason), Array(repeating: .notSelected, count: 4))
        XCTAssertEqual(plan.items.prefix(4).map(\.translation), items.prefix(4).map(\.translation), "kept as it was")
        XCTAssertEqual(ScreenTextPlacement.plan(items: plan.items, layout: layout), plan)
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
        XCTAssertEqual(Array(plan.items.prefix(2)), Array(items.prefix(2)))
        // Shown with nothing to draw is not shown (see testAShownItemWithoutATranslationIsNotShown).
        var untranslated = items[2]
        untranslated.decision = .hidden
        untranslated.reason = .notSelected
        XCTAssertEqual(plan.items[2], untranslated)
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

private extension ScreenTextPlacement.Subtitle {
    func shifted(by seconds: Double) -> Self {
        Self(start: start + seconds, end: end + seconds, text: text)
    }
}
