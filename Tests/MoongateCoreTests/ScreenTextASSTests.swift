import XCTest
@testable import MoongateCore

final class ScreenTextASSTests: XCTestCase {
    private let layout = SubtitleLayout(aspect: 16.0 / 9.0)

    private func label(
        _ lines: [String],
        start: Double = 1.5,
        end: Double = 4.25,
        x: Double = 0.5,
        y: Double = 0.25,
        alignment: Int = 4,
        size: Int = 14
    ) -> ScreenTextLabel {
        ScreenTextLabel(
            itemID: "a", start: start, end: end, side: .right, lines: lines, fontSize: size,
            anchorX: x, anchorY: y, alignment: alignment, frame: ScreenTextBox(x: x, y: y, width: 0.1, height: 0.05)
        )
    }

    func testStyleLineLooksLikeTheSubtitles() {
        XCTAssertEqual(
            ScreenTextASS.styleLine(layout: layout),
            "Style: Screen,\(SubtitleLayout.fontName),13,&H0AFFFFFF,&H00FFFFFF,&H00000000,&H7F000000,0,0,0,0,100,100,0,0,1,1,0,7,0,0,0,1"
        )
        let yellow = SubtitleLayout(aspect: 16.0 / 9.0, fontScale: 1.5, primaryColorBGRHex: "00FFFF")
        XCTAssertEqual(
            ScreenTextASS.styleLine(layout: yellow),
            "Style: Screen,\(SubtitleLayout.fontName),20,&H0A00FFFF,&H00FFFFFF,&H00000000,&H7F000000,0,0,0,0,100,100,0,0,1,1,0,7,0,0,0,1"
        )
        // As many fields as the script's style format names.
        XCTAssertEqual(ScreenTextASS.styleLine(layout: layout).split(separator: ",").count, 23)
    }

    func testDialogueLineIsPositionedOnTheScriptCanvas() {
        XCTAssertEqual(
            ScreenTextASS.dialogueLines(for: [label(["营业中"])], layout: layout),
            [#"Dialogue: 1,0:00:01.50,0:00:04.25,Screen,,0,0,0,,{\an4\pos(256,72)\fs14\fad(120,120)}营业中"#]
        )
    }

    func testPositionFollowsThePictureShape() {
        // A portrait video has a narrower canvas; the height is always 288.
        let portrait = SubtitleLayout(aspect: 9.0 / 16.0)
        XCTAssertEqual(portrait.playResX, 162)
        XCTAssertEqual(
            ScreenTextASS.dialogueLines(for: [label(["营业中"], x: 0.25, y: 0.75, alignment: 6, size: 9)], layout: portrait),
            [#"Dialogue: 1,0:00:01.50,0:00:04.25,Screen,,0,0,0,,{\an6\pos(41,216)\fs9\fad(120,120)}营业中"#]
        )
    }

    func testTwoLinesAndTimesPastAnHour() {
        XCTAssertEqual(
            ScreenTextASS.dialogueLines(
                for: [label(["这是一段比较", "长的翻译文字"], start: 3723.456, end: 3725, alignment: 8, size: 20)],
                layout: layout
            ),
            [#"Dialogue: 1,1:02:03.46,1:02:05.00,Screen,,0,0,0,,{\an8\pos(256,72)\fs20\fad(120,120)}这是一段比较\N长的翻译文字"#]
        )
    }

    func testTextIsEscapedTheWayBurnedSubtitlesAre() {
        let hostile = #"{\b1}bold{\r} C:\dir"#
        let lines = ScreenTextASS.dialogueLines(for: [label([hostile, "  second  "])], layout: layout)
        XCTAssertEqual(
            lines,
            [#"Dialogue: 1,0:00:01.50,0:00:04.25,Screen,,0,0,0,,{\an4\pos(256,72)\fs14\fad(120,120)}｛＼b1｝bold｛＼r｝ C:＼dir\Nsecond"#]
        )
        // Only the override block this function wrote is left.
        XCTAssertEqual(lines[0].filter { $0 == "{" }.count, 1)
        XCTAssertEqual(lines[0].filter { $0 == "}" }.count, 1)

        // The same text in a subtitle cue comes out the same.
        let burned = FFmpegBurner.makeASS(cues: [
            SubtitleCue(index: 1, start: "00:00:01,500", end: "00:00:04,250", text: hostile),
        ])
        XCTAssertTrue(burned.contains(#"｛＼b1｝bold｛＼r｝ C:＼dir"#))
        XCTAssertEqual(FFmpegBurner.escapeASSText(hostile), #"｛＼b1｝bold｛＼r｝ C:＼dir"#)
    }

    func testLabelsWithoutTextOrTimeGiveNoLine() {
        let labels = [
            label([]),
            label(["  ", ""]),
            label(["营业中"], start: 4, end: 4),
            label(["营业中"], start: 4, end: 4.004),
            label(["营业中"], start: .nan, end: 5),
            label(["营业中"], size: 0),
            label(["留下"], start: 0, end: 1),
        ]
        XCTAssertEqual(
            ScreenTextASS.dialogueLines(for: labels, layout: layout),
            [#"Dialogue: 1,0:00:00.00,0:00:01.00,Screen,,0,0,0,,{\an4\pos(256,72)\fs14\fad(120,120)}留下"#]
        )
        XCTAssertEqual(ScreenTextASS.dialogueLines(for: [], layout: layout), [])
    }

    func testOneLinePerLabelInOrder() {
        let lines = ScreenTextASS.dialogueLines(
            for: [label(["一"], start: 5, end: 6), label(["二"], start: 1, end: 2)], layout: layout
        )
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasSuffix("}一"))
        XCTAssertTrue(lines[1].hasSuffix("}二"))
    }

    func testTimestamps() {
        XCTAssertEqual(ScreenTextASS.timestamp(0), "0:00:00.00")
        XCTAssertEqual(ScreenTextASS.timestamp(59.999), "0:01:00.00")
        XCTAssertEqual(ScreenTextASS.timestamp(61.234), "0:01:01.23")
        XCTAssertEqual(ScreenTextASS.timestamp(-3), "0:00:00.00")
    }

    func testPlannedLabelsBecomeLines() {
        let item = ScreenTextDocument.Item(
            id: "a", start: 2, end: 6, box: ScreenTextBox(x: 0.2, y: 0.4, width: 0.2, height: 0.05),
            original: "OPEN", translation: "营业中", decision: .shown, reason: .important
        )
        let plan = ScreenTextPlacement.plan(items: [item], layout: layout)
        // Anchor x = (0.4 + 5.6 / 512) × 512 = 210.4, y = 0.425 × 288 = 122.4.
        XCTAssertEqual(
            ScreenTextASS.dialogueLines(for: plan.labels, layout: layout),
            [#"Dialogue: 1,0:00:02.00,0:00:06.00,Screen,,0,0,0,,{\an4\pos(210,122)\fs14\fad(120,120)}营业中"#]
        )
    }
}
