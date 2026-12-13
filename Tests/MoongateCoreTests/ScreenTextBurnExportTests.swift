import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// P3 of on-screen text translation: the overlay a burn carries, the ASS it
/// becomes, the export path that hands it to the burner, glosses in exported
/// subtitle files, and the stale mark. Temporary folders and fakes only: no
/// ffmpeg, no network, nothing of the person's library.
@MainActor
final class ScreenTextBurnExportTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("p3-burn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Fixtures

    private let fileCues = [
        SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:04,000", text: "山姆·奥特曼来了\nSam Altman is here"),
        SubtitleCue(index: 2, start: "00:00:04,500", end: "00:00:06,000", text: "第二句\nSecond line"),
    ]

    private var subtitles: SubtitleDocument {
        SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 1, end: 4, original: "Sam Altman is here", translation: "山姆·奥特曼来了"),
            .init(start: 4.5, end: 6, original: "Second line", translation: "第二句"),
        ])
    }

    private func sign(
        _ id: String = "sign",
        translation: String? = "营业中",
        decision: ScreenTextDocument.Decision = .shown,
        reason: ScreenTextDocument.Reason = .important
    ) -> ScreenTextDocument.Item {
        ScreenTextDocument.Item(
            id: id, start: 2, end: 5,
            box: ScreenTextBox(x: 0.2, y: 0.3, width: 0.2, height: 0.05),
            original: "OPEN", translation: translation, decision: decision, reason: reason, importance: 3
        )
    }

    private func altman(
        verified: Bool = true,
        sources: [String] = ["https://example.com/altman"],
        removed: Bool = false,
        cue: Int = 0,
        start: Double = 1
    ) -> ScreenTextDocument.Gloss {
        ScreenTextDocument.Gloss(
            id: "g1", term: "山姆·奥特曼", gloss: "OpenAI CEO", sources: sources,
            cueKey: SubtitleDocument.CueKey(index: cue, start: start), verified: verified, userRemoved: removed
        )
    }

    private func screenText(
        items: [ScreenTextDocument.Item]? = nil,
        glosses: [ScreenTextDocument.Gloss]? = nil
    ) -> ScreenTextDocument {
        ScreenTextDocument(targetLanguage: "zh-Hans", items: items ?? [sign()], glosses: glosses ?? [altman()])
    }

    private func overlay(
        _ document: ScreenTextDocument? = nil,
        screenText: Bool = true,
        glosses: Bool = true
    ) -> BurnOverlay? {
        BurnOverlay.make(
            document: document ?? self.screenText(),
            cues: BurnOverlay.cues(of: subtitles),
            includeScreenText: screenText,
            includeGlosses: glosses
        )
    }

    // MARK: - The overlay

    func testTheOverlayFollowsTheTwoSwitches() throws {
        let both = try XCTUnwrap(overlay())
        XCTAssertEqual(both.screenItems.map(\.id), ["sign"])
        XCTAssertEqual(both.glosses.map(\.id), ["g1"])
        XCTAssertEqual(both.cues.map(\.translation), ["山姆·奥特曼来了", "第二句"])
        XCTAssertEqual(both.cues.map(\.key), [
            SubtitleDocument.CueKey(index: 0, start: 1), SubtitleDocument.CueKey(index: 1, start: 4.5),
        ])

        let screenOnly = try XCTUnwrap(overlay(glosses: false))
        XCTAssertTrue(screenOnly.hasScreenText)
        XCTAssertFalse(screenOnly.hasGlosses)
        XCTAssertTrue(screenOnly.glosses.isEmpty)

        let glossesOnly = try XCTUnwrap(overlay(screenText: false))
        XCTAssertFalse(glossesOnly.hasScreenText)
        XCTAssertTrue(glossesOnly.screenItems.isEmpty)
        XCTAssertTrue(glossesOnly.hasGlosses)

        XCTAssertNil(overlay(screenText: false, glosses: false))
        XCTAssertNil(BurnOverlay.make(document: nil, cues: BurnOverlay.cues(of: subtitles),
                                      includeScreenText: true, includeGlosses: true))
    }

    func testNothingToDrawMakesNoOverlay() {
        // Hidden or untranslated texts, and glosses that may not be shown:
        // unverified, without a source, removed by the person.
        let nothing = screenText(
            items: [
                sign("hidden", decision: .hidden, reason: .decorative),
                sign("untranslated", translation: "  "),
                sign("userHidden", decision: .hidden, reason: .userHidden),
            ],
            glosses: [altman(verified: false), altman(sources: []), altman(sources: [" "]), altman(removed: true)]
        )
        XCTAssertNil(overlay(nothing))

        // A text left out for lack of room is considered again: room depends
        // on the layout of the video being burned.
        let noRoom = screenText(items: [sign(decision: .hidden, reason: .noRoom)], glosses: [])
        XCTAssertEqual(overlay(noRoom)?.screenItems.count, 1)

        // Hidden texts stay in the overlay as obstacles once anything is drawn.
        let mixed = screenText(items: [sign(), sign("hidden", decision: .hidden, reason: .decorative)], glosses: [])
        XCTAssertEqual(overlay(mixed)?.screenItems.map(\.id), ["sign", "hidden"])

        // Glosses without a translated cue to go in.
        XCTAssertNil(BurnOverlay.make(
            document: screenText(items: []), cues: [], includeScreenText: true, includeGlosses: true
        ))
    }

    func testThePlayerSwitchesAreOnUntilTurnedOff() throws {
        XCTAssertEqual(ScreenTextPreferences.showsScreenTextKey, "player.screenText")
        XCTAssertEqual(ScreenTextPreferences.showsGlossesKey, "player.glosses")
        let suite = "p3-burn-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(ScreenTextPreferences.showsScreenText(in: defaults))
        XCTAssertTrue(ScreenTextPreferences.showsGlosses(in: defaults))
        defaults.set(false, forKey: ScreenTextPreferences.showsScreenTextKey)
        XCTAssertFalse(ScreenTextPreferences.showsScreenText(in: defaults))
        XCTAssertTrue(ScreenTextPreferences.showsGlosses(in: defaults))
        defaults.set(false, forKey: ScreenTextPreferences.showsGlossesKey)
        XCTAssertFalse(ScreenTextPreferences.showsGlosses(in: defaults))
    }

    // MARK: - ASS

    func testWithoutAnOverlayTheASSIsByteForByteTheGolden() throws {
        // What `make` gives when there is nothing, an overlay with nothing in
        // it, and one whose content ends up nowhere (the gloss names a cue the
        // file does not have; the text has no free place).
        let lost = BurnOverlay(
            screenItems: [ScreenTextDocument.Item(
                id: "full", start: 0, end: 30, box: ScreenTextBox(x: 0, y: 0, width: 1, height: 1),
                original: "WALL", translation: "墙", decision: .shown, reason: .important
            )],
            glosses: [altman(cue: 7, start: 99)],
            cues: BurnOverlay.cues(of: subtitles)
        )
        let overlays: [BurnOverlay?] = [nil, BurnOverlay(), lost]
        for overlay in overlays {
            for fixture in GoldenASSFixture.cases {
                let ass = FFmpegBurner.makeASS(
                    cues: GoldenASSFixture.cues,
                    aspect: fixture.aspect,
                    fontScale: fixture.scale,
                    alignment: fixture.alignment,
                    primaryColorBGRHex: fixture.color,
                    overlay: overlay
                )
                XCTAssertEqual(
                    Data(ass.utf8),
                    try GoldenSubtitleOutputTests.golden("ass-\(fixture.name).ass"),
                    "burned ASS changed for \(fixture.name)"
                )
            }
            let chineseOnly = [
                SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:02,000", text: "仅中文第一句"),
                SubtitleCue(index: 2, start: "00:00:02,500", end: "00:00:04,000", text: "仅中文第二句，稍微长一点点"),
            ]
            XCTAssertEqual(
                Data(FFmpegBurner.makeASS(cues: chineseOnly, overlay: overlay).utf8),
                try GoldenSubtitleOutputTests.golden("ass-chineseonly.ass")
            )
        }
    }

    func testASmallOverlayGivesExactlyThisASS() throws {
        let ass = FFmpegBurner.makeASS(cues: fileCues, overlay: try XCTUnwrap(overlay()))
        // The label hangs to the right of the sign (box 0.2–0.4 × 0.3–0.35 of
        // a 512×288 canvas): as tall as the sign (0.05 × 288 ≈ 14), 0.4 em
        // away (0.4 + 0.4 × 14 / 512 → x 210), on its middle line (y 94).
        let expected = #"""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 512
        PlayResY: 288
        WrapStyle: 2
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: ZH,FONT,13,&H0AFFFFFF,&H00FFFFFF,&H00000000,&H7F000000,0,0,0,0,100,100,0,0,1,1,0,2,13,13,20,1
        Style: Screen,FONT,13,&H0AFFFFFF,&H00FFFFFF,&H00000000,&H7F000000,0,0,0,0,100,100,0,0,1,1,0,7,0,0,0,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:04.00,ZH,,0,0,0,,山姆·奥特曼（OpenAI CEO）来了\N{\fs10\alpha&H33&}Sam Altman is here
        Dialogue: 0,0:00:04.50,0:00:06.00,ZH,,0,0,0,,第二句\N{\fs10\alpha&H33&}Second line
        Dialogue: 1,0:00:02.00,0:00:05.00,Screen,,0,0,0,,{\an4\pos(210,94)\fs14\fad(120,120)}营业中

        """#.replacingOccurrences(of: "FONT", with: SubtitleLayout.fontName)
        XCTAssertEqual(ass, expected)

        // Each switch alone changes only its own part.
        let plain = FFmpegBurner.makeASS(cues: fileCues)
        let screenOnly = FFmpegBurner.makeASS(cues: fileCues, overlay: try XCTUnwrap(overlay(glosses: false)))
        XCTAssertEqual(
            screenOnly,
            expected.replacingOccurrences(of: "（OpenAI CEO）", with: "")
        )
        let glossesOnly = FFmpegBurner.makeASS(cues: fileCues, overlay: try XCTUnwrap(overlay(screenText: false)))
        XCTAssertEqual(glossesOnly, plain.replacingOccurrences(of: "山姆·奥特曼来了", with: "山姆·奥特曼（OpenAI CEO）来了"))
        XCTAssertFalse(glossesOnly.contains("Screen"), "No style without a positioned line")
    }

    func testABurnedLabelKeepsClearOfTheSubtitleLinesBurnedWithIt() throws {
        // A source caption in the lower-left corner, as in a real talk show.
        let caption = ScreenTextDocument.Item(
            id: "source", start: 1, end: 4,
            box: ScreenTextBox(x: 0.05, y: 0.925, width: 0.08, height: 0.03),
            original: "SOURCE: META", translation: "来源：Meta", decision: .shown, reason: .important, importance: 2
        )
        let overlay = try XCTUnwrap(BurnOverlay.make(
            document: screenText(items: [caption], glosses: []), cues: [],
            includeScreenText: true, includeGlosses: false
        ))
        func burned(_ text: String) -> String {
            FFmpegBurner.makeASS(
                cues: [SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:04,000", text: text)],
                overlay: overlay
            )
        }
        XCTAssertTrue(burned("山姆·奥特曼来了\nSam Altman is here").contains(",Screen,,"), "short lines leave the corner free")
        let long = burned("我们一次又一次地问同一个问题\nand that is the reason why we keep asking the same question over and over again today")
        XCTAssertFalse(long.contains(",Screen,,"), "a line reaching the corner is not drawn over")
        // Without cues the burner does not know the lines: the whole band stays free.
        XCTAssertFalse(FFmpegBurner.makeASS(cues: [], overlay: overlay).contains(",Screen,,"))
    }

    func testTextFromRecognitionAndTheModelCannotOpenAnOverrideBlock() throws {
        let hostile = screenText(
            items: [sign(translation: #"{\pos(0,0)\fs99}打折\N"#)],
            glosses: [ScreenTextDocument.Gloss(
                id: "g1", term: "山姆·奥特曼", gloss: #"{\b1}CEO\N"#, sources: ["https://example.com"],
                cueKey: SubtitleDocument.CueKey(index: 0, start: 1), verified: true
            )]
        )
        let ass = FFmpegBurner.makeASS(cues: fileCues, overlay: try XCTUnwrap(overlay(hostile)))
        let events = ass.components(separatedBy: "[Events]\n").last ?? ""
        let lines = events.split(separator: "\n").filter { $0.hasPrefix("Dialogue: ") }
        XCTAssertEqual(lines.count, 3, "No line was added or split")
        XCTAssertTrue(lines[0].hasSuffix(#"山姆·奥特曼（｛＼b1｝CEO＼N）来了\N{\fs10\alpha&H33&}Sam Altman is here"#))
        XCTAssertTrue(lines[2].hasSuffix(#"\fad(120,120)}｛＼pos(0,0)＼fs99｝打折＼N"#))
    }

    /// A reading in the source script is a natural thing to find in a gloss.
    /// In a burned bilingual cue it would make the Chinese line count as the
    /// original: small, and glued to the line below.
    func testAGlossInTheSourceScriptLeavesTheBurnedCueAsItIs() throws {
        let cues = [SubtitleCue(
            index: 1, start: "00:00:01,000", end: "00:00:04,000", text: "他在任天堂工作\n彼は任天堂で働いています"
        )]
        let document = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 1, end: 4, original: "彼は任天堂で働いています", translation: "他在任天堂工作"),
        ])
        func nintendo(_ text: String) -> ScreenTextDocument {
            screenText(items: [], glosses: [ScreenTextDocument.Gloss(
                id: "g1", term: "任天堂", gloss: text, sources: ["https://example.com"],
                cueKey: SubtitleDocument.CueKey(index: 0, start: 1), verified: true
            )])
        }
        func burned(_ text: String) throws -> String {
            let overlay = try XCTUnwrap(BurnOverlay.make(
                document: nintendo(text), cues: BurnOverlay.cues(of: document),
                includeScreenText: false, includeGlosses: true
            ))
            return FFmpegBurner.makeASS(cues: cues, overlay: overlay)
        }
        let plain = FFmpegBurner.makeASS(cues: cues)
        XCTAssertTrue(plain.contains(#"他在任天堂工作\N{\fs10\alpha&H33&}彼は任天堂で働いています"#))

        XCTAssertEqual(try burned("にんてんどう，游戏公司"), plain)
        XCTAssertEqual(try burned("닌텐도，游戏公司"), plain)
        XCTAssertNil(SubtitleExport.glossed(document, screenText: nintendo("にんてんどう，游戏公司")))

        // The same gloss without the reading goes in, and both lines keep their look.
        XCTAssertEqual(
            try burned("游戏公司"),
            plain.replacingOccurrences(of: "他在任天堂工作", with: "他在任天堂（游戏公司）工作")
        )
    }

    /// A line break inside a gloss would end the Dialogue line (and could
    /// start one of the model's own), and break an exported subtitle file.
    func testAGlossWithALineBreakInsideIsNotUsed() throws {
        let plain = FFmpegBurner.makeASS(cues: fileCues)
        for text in [
            "Open\rAI CEO", "Open\nAI CEO", "Open\u{2028}AI CEO", "Open\u{85}AI CEO",
            "A\rDialogue: 0,0:00:00.00,9:00:00.00,ZH,,0,0,0,,X",
        ] {
            let broken = screenText(glosses: [ScreenTextDocument.Gloss(
                id: "g1", term: "山姆·奥特曼", gloss: text, sources: ["https://example.com"],
                cueKey: SubtitleDocument.CueKey(index: 0, start: 1), verified: true
            )])
            XCTAssertNil(overlay(broken, screenText: false), text.debugDescription)
            XCTAssertNil(SubtitleExport.glossed(subtitles, screenText: broken), text.debugDescription)
            // Also on a wide picture, where a long gloss fits.
            let withSign = try XCTUnwrap(overlay(broken))
            XCTAssertFalse(withSign.hasGlosses)
            let ass = FFmpegBurner.makeASS(cues: fileCues, aspect: 3.5, overlay: withSign)
            XCTAssertFalse(ass.contains("\r"))
            XCTAssertEqual(ass.components(separatedBy: "Dialogue: ").count - 1, 3)
        }
        XCTAssertFalse(plain.contains("\r"))

        // An overlay built by hand does not get it past the injector either.
        let direct = BurnOverlay(
            glosses: [ScreenTextDocument.Gloss(
                id: "g1", term: "山姆·奥特曼", gloss: "Open\rAI CEO", sources: ["https://example.com"],
                cueKey: SubtitleDocument.CueKey(index: 0, start: 1), verified: true
            )],
            cues: BurnOverlay.cues(of: subtitles)
        )
        XCTAssertEqual(FFmpegBurner.makeASS(cues: fileCues, overlay: direct), plain)

        // A carriage return never reaches a Dialogue line.
        XCTAssertEqual(FFmpegBurner.escapeASSText(" a\rb{c} "), "ab｛c｝")
    }

    /// The sidecar is a file: a box far outside the picture must not bring
    /// the burn down.
    func testABoxFarOutsideThePictureIsLeftOut() throws {
        func item(_ id: String, _ box: ScreenTextBox) -> ScreenTextDocument.Item {
            ScreenTextDocument.Item(
                id: id, start: 2, end: 5, box: box,
                original: "OPEN", translation: "营业中", decision: .shown, reason: .important, importance: 3
            )
        }
        let huge = item("huge", ScreenTextBox(x: 0.2, y: 0.3, width: 0.2, height: 1e30))
        let far = item("far", ScreenTextBox(x: -4, y: 0.3, width: 0.2, height: 0.05))
        let written = ScreenTextDocument(targetLanguage: "zh-Hans", items: [huge], glosses: [])
        let read = try XCTUnwrap(ScreenTextDocument.decode(try written.encodedData()))
        XCTAssertNil(BurnOverlay.make(
            document: read, cues: BurnOverlay.cues(of: subtitles), includeScreenText: true, includeGlosses: false
        ))

        let mixed = try XCTUnwrap(overlay(screenText(items: [huge, sign(), far], glosses: [])))
        XCTAssertEqual(mixed.screenItems.map(\.id), ["sign"])
        XCTAssertEqual(
            FFmpegBurner.makeASS(cues: fileCues, overlay: mixed),
            FFmpegBurner.makeASS(cues: fileCues, overlay: try XCTUnwrap(overlay(screenText(glosses: []))))
        )

        // The placement itself does not trap on such a box either.
        let layout = SubtitleLayout(aspect: 16.0 / 9.0)
        XCTAssertEqual(ScreenTextPlacement.fontSize(for: huge, layout: layout, constants: .standard), 20)
        XCTAssertNotNil(ScreenTextPlacement.plan(items: [huge], layout: layout))
        let direct = BurnOverlay(screenItems: [huge])
        XCTAssertFalse(FFmpegBurner.makeASS(cues: fileCues, overlay: direct).isEmpty)
    }

    func testAGlossOnlyGoesIntoTheCueTheFileReallyHas() throws {
        let overlay = try XCTUnwrap(overlay(screenText: false))
        let plan = overlay.resolved(layout: SubtitleLayout(aspect: 16.0 / 9.0)).glossPlan
        XCTAssertEqual(plan.assignments.count, 1)

        // The file says something else at that time: left alone.
        var other = fileCues
        other[0].text = "奥特曼到了\nSam Altman is here"
        XCTAssertEqual(overlay.applyingGlosses(plan, to: other).map(\.text), other.map(\.text))

        // Another start time: not that cue.
        let shifted = [SubtitleCue(index: 1, start: "00:00:01,200", end: "00:00:04,000", text: fileCues[0].text)]
        XCTAssertEqual(overlay.applyingGlosses(plan, to: shifted).map(\.text), [fileCues[0].text])

        // A translation-only file, and stray spaces around its lines.
        let translationOnly = [SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:04,000", text: " 山姆·奥特曼来了 ")]
        XCTAssertEqual(overlay.applyingGlosses(plan, to: translationOnly).map(\.text), ["山姆·奥特曼（OpenAI CEO）来了"])

        // Two cues starting together: the first is the document's first.
        let twice = [fileCues[0], fileCues[0]]
        XCTAssertEqual(overlay.applyingGlosses(plan, to: twice).map(\.text), [
            "山姆·奥特曼（OpenAI CEO）来了\nSam Altman is here", fileCues[0].text,
        ])
    }

    func testWithoutCuesPositionedTextStillGoesThroughASS() throws {
        let style = (aspect: 16.0 / 9.0, scale: 1.0, alignment: 2, color: "FFFFFF")
        func render(_ srt: String, _ overlay: BurnOverlay?) -> FFmpegBurner.SubtitleRender {
            FFmpegBurner.subtitleRender(
                srtText: srt, aspect: style.aspect, fontScale: style.scale, alignment: style.alignment,
                primaryColorBGRHex: style.color, overlay: overlay
            )
        }
        let fallback = FFmpegBurner.srtForceStyleFilter(fontScale: 1, alignment: 2, primaryColorBGRHex: "FFFFFF")
        let overlay = try XCTUnwrap(overlay())

        // As before the feature: no cues, the SRT as it is with a forced style.
        XCTAssertEqual(render("", nil), FFmpegBurner.SubtitleRender(ass: nil, copiesSRT: true, filter: fallback))
        XCTAssertEqual(render("not a subtitle", nil), FFmpegBurner.SubtitleRender(ass: nil, copiesSRT: true, filter: fallback))
        // Glosses alone have no cue to go in, so nothing changes either.
        XCTAssertEqual(
            render("", try XCTUnwrap(self.overlay(screenText: false))),
            FFmpegBurner.SubtitleRender(ass: nil, copiesSRT: true, filter: fallback)
        )

        // An empty subtitle and a sign to translate: an ASS with the label only.
        let empty = render(" \n", overlay)
        XCTAssertEqual(empty.filter, "subtitles=subs.ass")
        XCTAssertFalse(empty.copiesSRT)
        let ass = try XCTUnwrap(empty.ass)
        XCTAssertEqual(ass, FFmpegBurner.makeASS(cues: [], overlay: overlay))
        XCTAssertTrue(ass.contains("\nStyle: Screen,"))
        XCTAssertTrue(ass.hasSuffix(
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
                + #"Dialogue: 1,0:00:02.00,0:00:05.00,Screen,,0,0,0,,{\an4\pos(210,94)\fs14\fad(120,120)}营业中"# + "\n"
        ))
        XCTAssertFalse(ass.contains("Dialogue: 0,"))

        // A file our parser cannot read still goes to the renderer as it did,
        // with the labels on top.
        let unreadable = render("not a subtitle", overlay)
        XCTAssertTrue(unreadable.copiesSRT)
        XCTAssertEqual(unreadable.ass, ass)
        XCTAssertEqual(unreadable.filter, fallback + ",subtitles=subs.ass")

        // With cues: one ASS, with or without the overlay.
        let srt = SubtitleFormats.serializeSRT(fileCues)
        XCTAssertEqual(render(srt, nil), FFmpegBurner.SubtitleRender(
            ass: FFmpegBurner.makeASS(cues: fileCues), copiesSRT: false, filter: "subtitles=subs.ass"
        ))
        XCTAssertEqual(render(srt, overlay), FFmpegBurner.SubtitleRender(
            ass: FFmpegBurner.makeASS(cues: fileCues, overlay: overlay), copiesSRT: false, filter: "subtitles=subs.ass"
        ))
    }

    // MARK: - The burner protocol

    func testABurnerThatOnlyKnowsSubtitlesStillBurnsWhenGivenAnOverlay() async throws {
        let video = directory.appendingPathComponent("Clip.mp4")
        let subtitle = directory.appendingPathComponent("Clip.srt")
        try Data("bytes".utf8).write(to: video)
        try SubtitleFormats.serializeSRT(fileCues).write(to: subtitle, atomically: true, encoding: .utf8)
        let old: any SubtitleBurner = SubtitlesOnlyBurner()
        let output = try await old.burn(
            video: video, subtitle: subtitle, maxHeight: nil, backend: .auto, alwaysH264: false,
            control: nil, outputTag: nil, subtitleFontScale: 1, subtitleAlignment: 2,
            subtitleColorBGRHex: "FFFFFF", overlay: overlay()
        ) { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    }

    // MARK: - Export plan

    func testTheExportPlanCarriesTheOverlayOfTheSubtitleItBurns() throws {
        let item = try makeTranslatedItem(screenText: screenText())
        guard case .success(let plan) = BurnedExportPlan.make(
            item: item, root: directory, available: { _ in nil }, includeScreenText: true, includeGlosses: true
        ) else { return XCTFail("Expected a plan") }
        XCTAssertEqual(plan.subtitle.lastPathComponent, "Talk.zh-Hans.srt")
        XCTAssertNil(plan.subtitleText)
        XCTAssertEqual(plan.overlay, overlay())

        // The player's switches decide what goes in.
        func planned(screenText: Bool, glosses: Bool) -> BurnOverlay? {
            guard case .success(let plan) = BurnedExportPlan.make(
                item: item, root: directory, available: { _ in nil },
                includeScreenText: screenText, includeGlosses: glosses
            ) else { return nil }
            return plan.overlay
        }
        XCTAssertEqual(planned(screenText: true, glosses: false), overlay(glosses: false))
        XCTAssertEqual(planned(screenText: false, glosses: true), overlay(screenText: false))
        XCTAssertNil(planned(screenText: false, glosses: false))
    }

    func testAnItemWithoutScreenTextPlansExactlyAsBefore() throws {
        let item = try makeTranslatedItem(screenText: nil)
        guard case .success(let plan) = BurnedExportPlan.make(item: item, root: directory, available: { _ in nil }) else {
            return XCTFail("Expected a plan")
        }
        XCTAssertNil(plan.overlay)
        XCTAssertEqual(plan, BurnedExportPlan(
            versionID: try XCTUnwrap(item.latestVersion?.id),
            video: directory.appendingPathComponent("Talk/Talk.mp4"),
            subtitle: directory.appendingPathComponent("Talk/Talk.zh-Hans.srt")
        ))

        // A file that is there but not readable, one of a newer format, and
        // one the version does not list: all the same as none.
        let sidecar = directory.appendingPathComponent("Talk/Talk.zh-Hans.screen.json")
        try screenText().write(to: sidecar)
        guard case .success(let unlisted) = BurnedExportPlan.make(item: item, root: directory, available: { _ in nil }) else {
            return XCTFail("Expected a plan")
        }
        XCTAssertNil(unlisted.overlay)

        var listed = item
        listed.versions[0].artifacts.append(
            try LibraryArtifact(role: .screenText, relativePath: "Talk/Talk.zh-Hans.screen.json")
        )
        for broken in ["{", #"{"schemaVersion": 99, "items": [], "glosses": []}"#] {
            try Data(broken.utf8).write(to: sidecar)
            guard case .success(let plan) = BurnedExportPlan.make(item: listed, root: directory, available: { _ in nil }) else {
                return XCTFail("Expected a plan")
            }
            XCTAssertNil(plan.overlay)
        }
    }

    func testOnlyATranslatedSubtitleGetsAnOverlay() throws {
        // The source subtitle is what burns here; a screen-text file of some
        // other subtitle beside it does not belong to it.
        let folder = directory.appendingPathComponent("Solo", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("bytes".utf8).write(to: folder.appendingPathComponent("Solo.mp4"))
        try SubtitleFormats.serializeSRT(fileCues).write(
            to: folder.appendingPathComponent("Solo.en.srt"), atomically: true, encoding: .utf8
        )
        try screenText().write(to: folder.appendingPathComponent("Solo.en.screen.json"))
        let item = MoongateCore.LibraryItem(title: "Solo", versions: [LibraryVersion(
            number: 1,
            processing: completed(),
            artifacts: [
                try LibraryArtifact(role: .video, relativePath: "Solo/Solo.mp4"),
                try LibraryArtifact(role: .sourceSubtitle, relativePath: "Solo/Solo.en.srt"),
                try LibraryArtifact(role: .screenText, relativePath: "Solo/Solo.en.screen.json"),
            ]
        )])
        guard case .success(let plan) = BurnedExportPlan.make(item: item, root: directory, available: { _ in nil }) else {
            return XCTFail("Expected a plan")
        }
        XCTAssertEqual(plan.subtitle.lastPathComponent, "Solo.en.srt")
        XCTAssertNil(plan.overlay)
    }

    func testACorrectedTranslationStillGetsItsGloss() throws {
        var item = try makeTranslatedItem(screenText: screenText())
        let written = try SubtitleRevisionSave.write(
            .edit(SubtitleDocument.CueKey(index: 0, start: 1), original: nil, translation: "山姆·奥特曼到了"),
            item: item, root: directory
        )
        item = try XCTUnwrap(try SubtitleRevisionSave.record(written, in: item, root: directory))
        guard case .success(let plan) = BurnedExportPlan.make(
            item: item, root: directory, available: { _ in nil }, includeScreenText: false, includeGlosses: true
        ) else { return XCTFail("Expected a plan") }
        let overlay = try XCTUnwrap(plan.overlay)
        XCTAssertEqual(overlay.cues.first?.translation, "山姆·奥特曼到了")
        let burned = try String(contentsOf: plan.subtitle, encoding: .utf8)
        let ass = FFmpegBurner.makeASS(cues: SubtitleFormats.parseSRT(plan.subtitleText ?? burned), overlay: overlay)
        XCTAssertTrue(ass.contains(#",,山姆·奥特曼（OpenAI CEO）到了\N{"#))
    }

    // MARK: - The queue's export entry point

    func testAnExportHandsTheOverlayToTheBurner() async throws {
        let item = try makeTranslatedItem(screenText: screenText())
        guard case .success(let plan) = BurnedExportPlan.make(
            item: item, root: directory, available: { _ in nil }, includeScreenText: true, includeGlosses: true
        ) else { return XCTFail("Expected a plan") }
        let queue = QueueManager(engine: P3IdleEngine())
        let burner = OverlayRecordingBurner()
        queue.makeExportBurner = { burner }

        let withOverlay = expectation(description: "export with overlay")
        var outcome: Result<URL, Error>?
        queue.startExport(
            libraryItemID: item.id, libraryVersionID: plan.versionID, video: plan.video, subtitle: plan.subtitle,
            subtitleText: plan.subtitleText, overlay: plan.overlay, settings: AppSettings()
        ) { outcome = $0; withOverlay.fulfill() }
        await fulfillment(of: [withOverlay], timeout: 5)
        let output = try XCTUnwrap(try outcome?.get())
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(burner.overlays, [overlay()])
        XCTAssertEqual(burner.subtitles, [plan.subtitle], "The subtitle file itself is burned, unchanged")
        XCTAssertEqual(
            try String(contentsOf: plan.subtitle, encoding: .utf8), SubtitleFormats.serializeSRT(fileCues),
            "Glosses never reach the subtitle file"
        )

        // Without a document nothing is handed over.
        let bare = try makeTranslatedItem(screenText: nil, folder: "Bare")
        guard case .success(let barePlan) = BurnedExportPlan.make(item: bare, root: directory, available: { _ in nil }) else {
            return XCTFail("Expected a plan")
        }
        let without = expectation(description: "export without overlay")
        queue.startExport(
            libraryItemID: bare.id, libraryVersionID: barePlan.versionID, video: barePlan.video,
            subtitle: barePlan.subtitle, subtitleText: barePlan.subtitleText, overlay: barePlan.overlay,
            settings: AppSettings()
        ) { _ in without.fulfill() }
        await fulfillment(of: [without], timeout: 5)
        XCTAssertEqual(burner.overlays, [overlay(), nil])
    }

    // MARK: - Subtitle files with glosses

    func testASubtitleFileCarriesGlossesOnlyWhenAsked() throws {
        let document = subtitles
        let glossed = try XCTUnwrap(SubtitleExport.glossed(document, screenText: screenText()))
        XCTAssertEqual(glossed.cues.map(\.translation), ["山姆·奥特曼（OpenAI CEO）来了", "第二句"])
        XCTAssertEqual(glossed.cues.map(\.original), document.cues.map(\.original))
        XCTAssertEqual(document.cues.first?.translation, "山姆·奥特曼来了", "The document itself is not changed")

        XCTAssertEqual(SubtitleExport.srt(glossed, content: .bilingual), """
        1
        00:00:01,000 --> 00:00:04,000
        山姆·奥特曼（OpenAI CEO）来了
        Sam Altman is here

        2
        00:00:04,500 --> 00:00:06,000
        第二句
        Second line

        """)
        XCTAssertEqual(SubtitleExport.vtt(glossed, content: .translation), """
        WEBVTT

        00:00:01.000 --> 00:00:04.000
        山姆·奥特曼（OpenAI CEO）来了

        00:00:04.500 --> 00:00:06.000
        第二句

        """)
        XCTAssertEqual(SubtitleExport.txt(glossed, content: .translation), "山姆·奥特曼（OpenAI CEO）来了\n第二句\n")
        XCTAssertEqual(
            SubtitleExport.render(glossed, format: .srt, content: .original),
            SubtitleExport.render(document, format: .srt, content: .original)
        )

        // Translations of on-screen text are never in a subtitle file.
        for format in SubtitleExport.Format.allCases {
            XCTAssertFalse(SubtitleExport.render(glossed, format: format, content: .bilingual).contains("营业中"))
        }

        // Nothing usable: no glossed copy, so the choice is not offered.
        XCTAssertNil(SubtitleExport.glossed(document, screenText: nil))
        XCTAssertNil(SubtitleExport.glossed(document, screenText: screenText(glosses: [])))
        XCTAssertNil(SubtitleExport.glossed(document, screenText: screenText(glosses: [altman(verified: false)])))
        XCTAssertNil(SubtitleExport.glossed(document, screenText: screenText(glosses: [altman(cue: 5, start: 60)])))
    }

    func testAGlossGoesIntoTheCorrectedTranslation() throws {
        var document = subtitles
        XCTAssertTrue(document.revise(
            SubtitleDocument.CueKey(index: 0, start: 1), original: nil, translation: "山姆·奥特曼到了",
            at: Date(timeIntervalSince1970: 10)
        ))
        let glossed = try XCTUnwrap(SubtitleExport.glossed(document, screenText: screenText()))
        XCTAssertEqual(glossed.cues.first?.shownTranslation, "山姆·奥特曼（OpenAI CEO）到了")
        XCTAssertEqual(glossed.cues.first?.translation, "山姆·奥特曼来了", "What was produced stays")
    }

    func testTheSubtitleFileWriterWritesGlossesForTheChosenContent() throws {
        let item = try makeTranslatedItem(screenText: screenText())
        let version = try XCTUnwrap(item.latestVersion)
        let root = directory!
        let resolve = { LibraryFileLocation.url(for: $0, root: root) }
        let document = try XCTUnwrap(SubtitleRevisionFiles.load(for: version, resolve: resolve)?.document)
        let glossed = try XCTUnwrap(SubtitleFileExport.glossed(document, version: version, resolve: resolve))

        let withGlosses = directory.appendingPathComponent("with.srt")
        try SubtitleFileExport.write(document, glossed: glossed, format: .srt, content: .translation, to: withGlosses)
        XCTAssertEqual(try String(contentsOf: withGlosses, encoding: .utf8), SubtitleExport.srt(glossed, content: .translation))
        XCTAssertTrue(try String(contentsOf: withGlosses, encoding: .utf8).contains("山姆·奥特曼（OpenAI CEO）来了"))

        // Unticked (the default): the file is what it always was.
        let plain = directory.appendingPathComponent("plain.srt")
        try SubtitleFileExport.write(document, format: .srt, content: .translation, to: plain)
        XCTAssertEqual(try String(contentsOf: plain, encoding: .utf8), SubtitleExport.srt(document, content: .translation))
        XCTAssertFalse(try String(contentsOf: plain, encoding: .utf8).contains("OpenAI"))

        // The original alone has no translation to carry a gloss.
        XCTAssertFalse(SubtitleFileExport.carriesGlosses(.original))
        XCTAssertTrue(SubtitleFileExport.carriesGlosses(.translation))
        XCTAssertTrue(SubtitleFileExport.carriesGlosses(.bilingual))
        let original = directory.appendingPathComponent("original.txt")
        try SubtitleFileExport.write(document, glossed: glossed, format: .txt, content: .original, to: original)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "Sam Altman is here\nSecond line\n")

        // No screen-text file: nothing to offer.
        let bare = try makeTranslatedItem(screenText: nil, folder: "Bare")
        let bareVersion = try XCTUnwrap(bare.latestVersion)
        let bareDocument = try XCTUnwrap(SubtitleRevisionFiles.load(for: bareVersion, resolve: resolve)?.document)
        XCTAssertNil(SubtitleFileExport.glossed(bareDocument, version: bareVersion, resolve: resolve))
    }

    // MARK: - The stale mark

    func testEditingScreenTextMarksAnEarlierBurnedVideoStale() throws {
        let burnedAt = Date(timeIntervalSince1970: 1_000)
        let version = LibraryVersion(number: 1, processing: completed(), artifacts: [
            try LibraryArtifact(role: .video, relativePath: "Talk/Talk.mp4"),
            try LibraryArtifact(role: .renderedVideo, relativePath: "Talk/Talk（字幕版）.mp4", modifiedAt: burnedAt),
        ])
        let item = MoongateCore.LibraryItem(title: "Talk", versions: [version])
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(version))

        let editedAt = Date(timeIntervalSince1970: 2_000)
        let edited = try XCTUnwrap(SubtitleRevisionMark.recordingScreenTextEdit(in: item, versionID: version.id, at: editedAt))
        XCTAssertEqual(edited.versions[0].subtitlesRevisedAt, editedAt)
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(edited.versions[0]))
        XCTAssertEqual(edited.versions[0].artifacts, version.artifacts, "Only the date changes")

        // An export made afterwards carries the edit: the mark goes.
        var exported = edited
        exported.versions[0].artifacts.append(try LibraryArtifact(
            role: .export, relativePath: "Talk/Talk（字幕版）-2.mp4", modifiedAt: Date(timeIntervalSince1970: 3_000)
        ))
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(exported.versions[0]))

        // The date never moves back, and a version that is gone is not invented.
        let earlier = try XCTUnwrap(SubtitleRevisionMark.recordingScreenTextEdit(
            in: edited, versionID: version.id, at: Date(timeIntervalSince1970: 1_500)
        ))
        XCTAssertEqual(earlier.versions[0].subtitlesRevisedAt, editedAt)
        XCTAssertNil(SubtitleRevisionMark.recordingScreenTextEdit(in: item, versionID: UUID(), at: editedAt))

        // Without a burned video there is nothing to mark, now or later.
        let clean = MoongateCore.LibraryItem(title: "Clean", versions: [
            LibraryVersion(number: 1, processing: completed(), artifacts: [
                try LibraryArtifact(role: .video, relativePath: "Clean/Clean.mp4"),
            ]),
        ])
        let cleanEdited = try XCTUnwrap(SubtitleRevisionMark.recordingScreenTextEdit(
            in: clean, versionID: clean.versions[0].id, at: editedAt
        ))
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(cleanEdited.versions[0]))
    }

    // MARK: - Helpers

    private func completed() -> ProcessingSummary {
        ProcessingSummary(
            state: .completed, stage: .complete, progress: 1,
            configuration: LibraryProcessingConfiguration(targetLanguage: "zh-Hans")
        )
    }

    /// A video with a bilingual SRT and its subtitle document, written the
    /// way the translator does, and optionally the on-screen text beside them.
    private func makeTranslatedItem(
        screenText: ScreenTextDocument?,
        folder name: String = "Talk"
    ) throws -> MoongateCore.LibraryItem {
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("bytes".utf8).write(to: folder.appendingPathComponent("\(name).mp4"))
        let srt = folder.appendingPathComponent("\(name).zh-Hans.srt")
        try SubtitleFormats.serializeSRT(fileCues).write(to: srt, atomically: true, encoding: .utf8)
        let source = [
            SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:04,000", text: "Sam Altman is here"),
            SubtitleCue(index: 2, start: "00:00:04,500", end: "00:00:06,000", text: "Second line"),
        ]
        ConfiguredTranslator.writeSubtitleDocumentSidecar(
            cues: source,
            translatedLines: [("山姆·奥特曼来了", false), ("第二句", false)],
            style: .bilingual,
            targetLanguage: "zh-Hans",
            besideTranslatedSubtitle: srt
        )
        var artifacts = [
            try LibraryArtifact(role: .video, relativePath: "\(name)/\(name).mp4"),
            try LibraryArtifact(role: .translatedSubtitle, relativePath: "\(name)/\(name).zh-Hans.srt"),
            try LibraryArtifact(role: .subtitleDocument, relativePath: "\(name)/\(name).zh-Hans.subtitles.json"),
        ]
        if let screenText {
            try screenText.write(to: ScreenTextDocument.sidecarURL(forTranslatedSubtitle: srt))
            artifacts.append(try LibraryArtifact(role: .screenText, relativePath: "\(name)/\(name).zh-Hans.screen.json"))
        }
        return MoongateCore.LibraryItem(
            title: name,
            versions: [LibraryVersion(number: 1, processing: completed(), artifacts: artifacts)]
        )
    }
}

// MARK: - Fakes

/// Downloads nothing; only the export entry point is used.
private actor P3IdleEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult { DownloadResult(files: []) }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    nonisolated func invalidateInfoCache(for url: String) {}
}

/// A burner written before overlays existed: it has the subtitle method only.
private struct SubtitlesOnlyBurner: SubtitleBurner {
    func burn(
        video: URL,
        subtitle: URL,
        maxHeight: Int?,
        backend: EncodeBackend,
        alwaysH264: Bool,
        control: TaskControlToken?,
        outputTag: String?,
        subtitleFontScale: Double,
        subtitleAlignment: Int,
        subtitleColorBGRHex: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let output = video.deletingLastPathComponent().appendingPathComponent("burned-\(UUID().uuidString).mp4")
        try Data("burned".utf8).write(to: output)
        return output
    }
}

/// Records the overlay and the subtitle each burn is given.
private final class OverlayRecordingBurner: SubtitleBurner, @unchecked Sendable {
    private let lock = NSLock()
    private var storedOverlays: [BurnOverlay?] = []
    private var storedSubtitles: [URL] = []

    var overlays: [BurnOverlay?] { lock.withLock { storedOverlays } }
    var subtitles: [URL] { lock.withLock { storedSubtitles } }

    func burn(
        video: URL,
        subtitle: URL,
        maxHeight: Int?,
        backend: EncodeBackend,
        alwaysH264: Bool,
        control: TaskControlToken?,
        outputTag: String?,
        subtitleFontScale: Double,
        subtitleAlignment: Int,
        subtitleColorBGRHex: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        XCTFail("An export goes through the method that takes an overlay")
        throw MoongateError.burnFailed("fixture")
    }

    func burn(
        video: URL,
        subtitle: URL,
        maxHeight: Int?,
        backend: EncodeBackend,
        alwaysH264: Bool,
        control: TaskControlToken?,
        outputTag: String?,
        subtitleFontScale: Double,
        subtitleAlignment: Int,
        subtitleColorBGRHex: String,
        overlay: BurnOverlay?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        lock.withLock {
            storedOverlays.append(overlay)
            storedSubtitles.append(subtitle)
        }
        let output = video.deletingLastPathComponent().appendingPathComponent("burned-\(UUID().uuidString).mp4")
        try Data("burned".utf8).write(to: output)
        return output
    }
}
