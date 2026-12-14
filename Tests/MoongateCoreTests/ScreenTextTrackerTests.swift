import XCTest
@testable import MoongateCore

final class ScreenTextTrackerTests: XCTestCase {
    private typealias Box = ScreenTextBox

    private func seen(
        _ time: Double, _ text: String, _ box: Box, _ confidence: Double = 0.9, read: Bool = true
    ) -> ScreenTextObservation {
        ScreenTextObservation(time: time, text: text, box: box, confidence: confidence, wasRead: read)
    }

    private let sign = Box(x: 0.1, y: 0.1, width: 0.3, height: 0.05)

    // MARK: Text similarity

    func testNormalisedLevenshtein() {
        XCTAssertEqual(ScreenTextMetrics.levenshtein(Array("kitten"), Array("sitting")), 3)
        XCTAssertEqual(ScreenTextMetrics.levenshtein([], Array("abc")), 3)
        XCTAssertEqual(ScreenTextMetrics.similarity("kitten", "sitting"), 1 - 3.0 / 7.0, accuracy: 1e-12)
        XCTAssertEqual(ScreenTextMetrics.similarity("Hello World", "hello\nworld"), 1, "case and whitespace do not count")
        XCTAssertEqual(ScreenTextMetrics.similarity("", ""), 1)
        XCTAssertEqual(ScreenTextMetrics.similarity("", "abc"), 0)
        XCTAssertEqual(ScreenTextMetrics.similarity("营业中", "营业时间"), 0.5)
    }

    func testIntersectionOverUnion() {
        let a = Box(x: 0, y: 0, width: 0.2, height: 0.1)
        XCTAssertEqual(a.intersectionOverUnion(a), 1)
        XCTAssertEqual(a.intersectionOverUnion(Box(x: 0.1, y: 0, width: 0.2, height: 0.1)), 1.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(a.intersectionOverUnion(Box(x: 0.5, y: 0.5, width: 0.2, height: 0.1)), 0)
        XCTAssertFalse(a.intersects(Box(x: 0.2, y: 0, width: 0.2, height: 0.1)), "sharing an edge is not overlapping")
        XCTAssertTrue(a.intersects(Box(x: 0.19, y: 0.05, width: 0.2, height: 0.1)))
    }

    // MARK: Blocks

    func testLinesCloseTogetherBecomeOneBlock() {
        let tracks = ScreenTextTracker.tracks(from: [
            // Gap 0.01 < 0.6 × 0.05, overlapping horizontally: one block.
            seen(0, "second line", Box(x: 0.1, y: 0.16, width: 0.25, height: 0.05)),
            seen(0, "First line", sign),
            // Same row, beside it: no horizontal overlap.
            seen(0, "Beside", Box(x: 0.6, y: 0.1, width: 0.2, height: 0.05)),
            // Below, but too far: gap 0.04 ≥ 0.03.
            seen(0, "Far below", Box(x: 0.1, y: 0.25, width: 0.3, height: 0.05)),
        ])
        XCTAssertEqual(tracks.map(\.text), ["First line\nsecond line", "Beside", "Far below"])
        let block = tracks[0].box
        XCTAssertEqual(block.x, 0.1, accuracy: 1e-12)
        XCTAssertEqual(block.y, 0.1, accuracy: 1e-12)
        XCTAssertEqual(block.width, 0.3, accuracy: 1e-12)
        XCTAssertEqual(block.height, 0.11, accuracy: 1e-12)
    }

    func testAChainOfLinesIsOneBlock() {
        let lines = (0..<4).map { seen(0, "line \($0)", Box(x: 0.2, y: 0.2 + 0.06 * Double($0), width: 0.3, height: 0.05)) }
        let tracks = ScreenTextTracker.tracks(from: lines.reversed())
        XCTAssertEqual(tracks.map(\.text), ["line 0\nline 1\nline 2\nline 3"])
    }

    func testTheGapIsMeasuredAgainstTheSmallerLine() {
        // Gap 0.02: under 0.6 × the title (0.06) but not under 0.6 × the caption (0.018).
        let tracks = ScreenTextTracker.tracks(from: [
            seen(0, "TITLE", Box(x: 0.1, y: 0.1, width: 0.4, height: 0.1)),
            seen(0, "caption", Box(x: 0.1, y: 0.22, width: 0.2, height: 0.03)),
        ])
        XCTAssertEqual(tracks.map(\.text), ["TITLE", "caption"])
    }

    // MARK: Tracks

    func testTheSameTextInTheSamePlaceIsOneTrackAcrossAShortGap() {
        // Seen at 0, 0.5 and 1.5: the missing second is bridged.
        let tracks = ScreenTextTracker.tracks(from: [0, 0.5, 1.5].map { seen($0, "OPEN", sign) })
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(tracks[0].start, 0)
        XCTAssertEqual(tracks[0].end, 1.5)
        XCTAssertEqual(tracks[0].samples.map(\.time), [0, 0.5, 1.5])
        XCTAssertEqual(tracks[0].duration, 1.5)
    }

    func testALongerGapStartsANewTrack() {
        let tracks = ScreenTextTracker.tracks(from: [0, 0.5, 1.6, 2.1].map { seen($0, "OPEN", sign) })
        XCTAssertEqual(tracks.map(\.start), [0, 1.6])
        XCTAssertEqual(tracks.map(\.end), [0.5, 2.1])
    }

    func testAnyOrderAndAnyRateGiveTheSameTracks() {
        let times = [0, 0.1, 0.35, 1.2, 1.25, 2.0]
        let observations = times.flatMap { [seen($0, "OPEN", sign), seen($0, "Menu", Box(x: 0.6, y: 0.6, width: 0.2, height: 0.05))] }
        let tracks = ScreenTextTracker.tracks(from: observations)
        XCTAssertEqual(tracks.map(\.text), ["OPEN", "Menu"])
        XCTAssertEqual(tracks.map(\.end), [2.0, 2.0])
        XCTAssertEqual(ScreenTextTracker.tracks(from: observations.reversed()), tracks)
    }

    func testDifferentTextOrADifferentPlaceIsADifferentTrack() {
        let tracks = ScreenTextTracker.tracks(from: [
            seen(0, "OPEN", sign),
            // Same place, another text: similarity 0.
            seen(0.5, "SALE", sign),
            // Same text, moved away: IoU 1/3 < 0.5.
            seen(1.0, "SALE", Box(x: 0.25, y: 0.1, width: 0.3, height: 0.05)),
        ])
        XCTAssertEqual(tracks.map(\.text), ["OPEN", "SALE", "SALE"])
        XCTAssertEqual(tracks.map(\.start), [0, 0.5, 1.0])
    }

    func testSlightlyDifferentReadingsAreLinkedAndTheWeightedMajorityWins() {
        // "HELL0 WORLD" is 0.9 similar to "HELLO WORLD".
        let tracks = ScreenTextTracker.tracks(from: [
            seen(0, "HELLO WORLD", sign, 0.55),
            seen(0.5, "HELL0 WORLD", sign, 0.9),
            seen(1.0, "HELLO WORLD", sign, 0.55),
            seen(1.5, "HELL0 WORLD", sign, 0.9),
            seen(2.0, "HELLO WORLD", sign, 0.55),
        ])
        XCTAssertEqual(tracks.count, 1)
        // 2 × 0.9 = 1.8 beats 3 × 0.55 = 1.65: confidence counts, not only how often.
        XCTAssertEqual(tracks[0].text, "HELL0 WORLD")
        XCTAssertEqual(tracks[0].meanConfidence, (3 * 0.55 + 2 * 0.9) / 5, accuracy: 1e-12)

        let even = ScreenTextTracker.tracks(from: [
            seen(0, "HELLO WORLD", sign, 0.8),
            seen(0.5, "HELL0 WORLD", sign, 0.8),
        ])
        XCTAssertEqual(even[0].text, "HELLO WORLD", "a tie goes to the reading seen first")
    }

    func testUnsureObservationsAreDropped() {
        let tracks = ScreenTextTracker.tracks(from: [
            seen(0, "OPEN", sign, 0.5),
            seen(0.5, "0PEN", sign, 0.49),
            seen(1.0, "OPEN", sign, 0.5),
            seen(1.0, "   ", Box(x: 0.5, y: 0.5, width: 0.1, height: 0.05)),
            seen(1.0, "nowhere", Box(x: 0.5, y: 0.5, width: 0, height: 0.05)),
            seen(.nan, "never", sign),
        ])
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(tracks[0].samples.map(\.time), [0, 1.0])
        XCTAssertEqual(tracks[0].meanConfidence, 0.5)
    }

    func testMedianBoxAndDrift() {
        let tracks = ScreenTextTracker.tracks(from: [
            seen(0, "SLIDING TITLE", Box(x: 0.10, y: 0.2, width: 0.6, height: 0.10)),
            seen(0.5, "SLIDING TITLE", Box(x: 0.12, y: 0.2, width: 0.6, height: 0.10)),
            seen(1.0, "SLIDING TITLE", Box(x: 0.20, y: 0.2, width: 0.6, height: 0.12)),
        ])
        XCTAssertEqual(tracks.count, 1)
        let track = tracks[0]
        XCTAssertEqual(track.box, Box(x: 0.12, y: 0.2, width: 0.6, height: 0.10), "the median of every side")
        XCTAssertEqual(track.samples.map(\.box.x), [0.10, 0.12, 0.20])
        // Median centre (0.42, 0.25); the last sample's is (0.50, 0.26).
        XCTAssertEqual(track.drift.centre, 0.08, accuracy: 1e-12)
        XCTAssertEqual(track.drift.heightChange, 0.2, accuracy: 1e-12)
    }

    func testAStillTextHasNoDrift() {
        let track = ScreenTextTracker.tracks(from: [0, 0.5, 1].map { seen($0, "OPEN", sign) })[0]
        XCTAssertEqual(track.drift, ScreenTextTrack.Drift(centre: 0, heightChange: 0))
        XCTAssertEqual(track.box, sign)
    }

    func testTwoTextsInOneFrameDoNotSwapTracks() {
        let upper = Box(x: 0.1, y: 0.1, width: 0.3, height: 0.05)
        let lower = Box(x: 0.1, y: 0.3, width: 0.3, height: 0.05)
        let tracks = ScreenTextTracker.tracks(from: [0, 0.5, 1].flatMap {
            [seen($0, "EXIT", lower), seen($0, "EXIT", upper)]
        })
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks.map(\.box), [upper, lower])
        XCTAssertEqual(tracks.map(\.samples.count), [3, 3])
    }

    func testNothingSeenGivesNoTracks() {
        XCTAssertEqual(ScreenTextTracker.tracks(from: []), [])
    }

    // MARK: Real check (2026-12-13)

    func testATextSeenInThreeFramesLastsThreeFrames() {
        // Frames half a second apart: seen at 20.5, 21 and 21.5, gone at 22.
        let observations = [20.5, 21, 21.5].map { seen($0, "WEEK", sign) }
        XCTAssertEqual(ScreenTextTracker.tracks(from: observations)[0].duration, 1.0, "without the frame interval")
        let track = ScreenTextTracker.tracks(from: observations, frameInterval: 0.5)[0]
        XCTAssertEqual(track.start, 20.5)
        XCTAssertEqual(track.end, 22)
        XCTAssertEqual(track.duration, 1.5)
        XCTAssertEqual(track.samples.map(\.time), [20.5, 21, 21.5], "the samples stay as seen")
        XCTAssertEqual(ScreenTextTracker.tracks(from: observations, frameInterval: -.infinity)[0].end, 21.5)
    }

    func testABlockThatCaughtOneLineMoreIsTheSameText() {
        // A chat question: the first frame read one line, the next two read both.
        let first = Box(x: 0.426, y: 0.27, width: 0.559, height: 0.072)
        let both = Box(x: 0.425, y: 0.27, width: 0.561, height: 0.101)
        let question = "Could you explain supersonic planes to me in a way a high schooler"
        let tracks = ScreenTextTracker.tracks(from: [
            seen(16, question, first),
            seen(16.5, question, Box(x: 0.425, y: 0.27, width: 0.561, height: 0.06)),
            seen(16.5, "would understand?", Box(x: 0.425, y: 0.335, width: 0.2, height: 0.036)),
            seen(17, question, Box(x: 0.425, y: 0.27, width: 0.561, height: 0.06)),
            seen(17, "would understand?", Box(x: 0.425, y: 0.335, width: 0.2, height: 0.036)),
        ], frameInterval: 0.5)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(tracks[0].text, question + "\nwould understand?", "the reading most frames agree on")
        XCTAssertEqual(tracks[0].start, 16)
        XCTAssertEqual(tracks[0].end, 17.5)
        XCTAssertEqual(tracks[0].box.height, both.height, accuracy: 1e-9)
        XCTAssertEqual(tracks[0].drift.heightChange, 0, accuracy: 1e-9, "a line more is not growing")

        // A block with fewer lines that are not among the track's is another text.
        let other = ScreenTextTracker.tracks(from: [
            seen(0, "SALE", Box(x: 0.1, y: 0.1, width: 0.3, height: 0.045)),
            seen(0, "TODAY ONLY", Box(x: 0.1, y: 0.155, width: 0.3, height: 0.045)),
            seen(0.5, "EXIT", Box(x: 0.1, y: 0.1, width: 0.3, height: 0.09)),
        ])
        XCTAssertEqual(other.map(\.text), ["SALE\nTODAY ONLY", "EXIT"])
    }

    // MARK: Unsure readings (2026-12-14)

    // Vision gave a Japanese music video's name cards 0.3 in every reading,
    // and 1 to digits it made out of the picture. Boxes as read there.
    private let nameLine = Box(x: 0.062, y: 0.781, width: 0.173, height: 0.083)
    private let voiceLine = Box(x: 0.050, y: 0.887, width: 0.242, height: 0.072)

    func testATextReadUnsureAgainAndAgainIsOneTrack() throws {
        // Read every 1.5 s, filled in between.
        let times = stride(from: 7.5, through: 12.0, by: 0.5).map { $0 }
        let tracks = ScreenTextTracker.tracks(
            from: times.map { seen($0, "ヤニねこ", nameLine, 0.3, read: $0.truncatingRemainder(dividingBy: 1.5) == 0) },
            frameInterval: 0.5
        )
        XCTAssertEqual(tracks.map(\.text), ["ヤニねこ"])
        let track = try XCTUnwrap(tracks.first)
        XCTAssertEqual(track.start, 7.5)
        XCTAssertEqual(track.end, 12.5)
        XCTAssertEqual(track.samples.count, 10)
        XCTAssertEqual(track.meanConfidence, 0.3, accuracy: 1e-12)

        // On screen for two seconds: read twice, filled in between.
        let twice = ScreenTextTracker.tracks(from: [48, 48.5, 49, 49.5, 50].map {
            seen($0, "アルねこ", nameLine, 0.3, read: $0 == 48 || $0 == 49.5)
        })
        XCTAssertEqual(twice.count, 1, "two readings are enough")
        XCTAssertEqual(try XCTUnwrap(twice.first).samples.map(\.time), [48, 48.5, 49, 49.5, 50])
    }

    func testASingleUnsureReadingIsStillDropped() {
        XCTAssertEqual(ScreenTextTracker.tracks(from: [seen(4.5, "Sine snm", nameLine, 0.3)]), [])
        // Filled in over the frames around it on a still picture, it is still one reading.
        let filled = ScreenTextTracker.tracks(from: [
            seen(9, "wmtl", nameLine, 0.3, read: false),
            seen(9.5, "wmtl", nameLine, 0.3, read: false),
            seen(10, "wmtl", nameLine, 0.3),
            seen(10.5, "wmtl", nameLine, 0.3, read: false),
        ])
        XCTAssertEqual(filled, [])
        // Two unsure readings of different texts in one place are two single readings.
        XCTAssertEqual(ScreenTextTracker.tracks(from: [seen(0, "wmtl", nameLine, 0.3), seen(0.5, "Boi2 UY", nameLine, 0.3)]), [])
        // Under the floor nothing counts, however often it is read.
        XCTAssertEqual(ScreenTextTracker.tracks(from: [0, 1.5, 3].map { seen($0, "OPEN", sign, 0.29) }), [])
    }

    func testASingleSureReadingIsKeptAsBefore() throws {
        let tracks = ScreenTextTracker.tracks(from: [
            seen(96, "Nol", Box(x: 0.796, y: 0.637, width: 0.046, height: 0.037), 0.5),
            seen(132, "9934", Box(x: 0.629, y: 0.844, width: 0.035, height: 0.115), 1),
        ])
        XCTAssertEqual(tracks.map(\.text), ["Nol", "9934"])
        XCTAssertEqual(tracks.map(\.samples.count), [1, 1])

        // A sure nameLine with an unsure line under it, both read once: the nameLine, as before.
        let card = ScreenTextTracker.tracks(from: [seen(37.5, "カンサイねこ", nameLine, 0.5), seen(37.5, "Cv 清水彩香", voiceLine, 0.3)])
        XCTAssertEqual(card.map(\.text), ["カンサイねこ"])
        let name = try XCTUnwrap(card.first)
        XCTAssertEqual(name.box, nameLine)
        XCTAssertEqual(name.meanConfidence, 0.5)
    }

    func testATwoLineNameCardReadUnsureIsOneTrackWithBothLines() throws {
        let times = stride(from: 15.0, through: 18.0, by: 0.5).map { $0 }
        let tracks = ScreenTextTracker.tracks(from: times.flatMap { time -> [ScreenTextObservation] in
            let read = time.truncatingRemainder(dividingBy: 1.5) == 0
            return [
                seen(time, "ヤクねこ", nameLine, 0.3, read: read),
                seen(time, time < 16.5 ? "Cv 松岡美里" : "CV 松岡美里", voiceLine, 0.3, read: read),
            ]
        }, frameInterval: 0.5)
        XCTAssertEqual(tracks.count, 1)
        let card = try XCTUnwrap(tracks.first)
        XCTAssertEqual(card.text, "ヤクねこ\nCV 松岡美里", "the reading most frames agree on")
        XCTAssertEqual(card.start, 15)
        XCTAssertEqual(card.end, 18.5)
        XCTAssertEqual(card.box, nameLine.union(voiceLine))

        // The sure nameLine of a card keeps the unsure line under it when that is read again.
        let mixed = ScreenTextTracker.tracks(from: [37.5, 38, 38.5, 39].flatMap {
            [seen($0, "カンサイねこ", nameLine, 0.5), seen($0, "Cv 清水彩香", voiceLine, 0.3, read: $0 == 37.5 || $0 == 39)]
        })
        XCTAssertEqual(mixed.map(\.text), ["カンサイねこ\nCv 清水彩香"])
    }

    func testAnUnsureLineReadOnceLeavesTheSureTextBesideItAsItWas() {
        let open = [0, 0.5, 1].map { seen($0, "OPEN", sign) }
        // Right under the sign in one frame, tall enough to move the block's centre.
        let junk = seen(0.5, "S tni, Th 1 tin", Box(x: 0.1, y: 0.16, width: 0.3, height: 0.3), 0.3)
        XCTAssertEqual(ScreenTextTracker.tracks(from: open + [junk]), ScreenTextTracker.tracks(from: open))
    }

    func testAnUnsureMisreadingOfASureTextReadOnceLeavesItAsItWas() {
        // A still picture is read every few seconds and filled in between,
        // so one unsure reading can stand for more frames than the sure one.
        let sure = seen(0, "WELCOME HOME", sign, 1)
        let misread = [0.5, 1, 1.5, 2].map { seen($0, "WELC0ME H0ME", sign, 0.3, read: $0 == 0.5) }
        XCTAssertEqual(
            ScreenTextTracker.tracks(from: [sure] + misread, frameInterval: 0.5),
            ScreenTextTracker.tracks(from: [sure], frameInterval: 0.5)
        )
    }

    func testAnUnsureLineUnderASureTextForAWhileDoesNotCutItUp() throws {
        let under = Box(x: 0.1, y: 0.155, width: 0.3, height: 0.05)
        let times = stride(from: 0.0, through: 6.0, by: 0.5).map { $0 }
        let sale = times.map { seen($0, "SALE", sign, 1) }
        // Read three times from 1.5 s to 4.5 s, filled in between.
        let offer = times.filter { $0 >= 1.5 && $0 <= 4.5 }.map {
            seen($0, "50% OFF", under, 0.3, read: [1.5, 3, 4.5].contains($0))
        }
        let tracks = ScreenTextTracker.tracks(from: sale + offer, frameInterval: 0.5)
        XCTAssertEqual(tracks.map(\.text), ["SALE"], "one track, read as most frames have it")
        let track = try XCTUnwrap(tracks.first)
        XCTAssertEqual(track.start, 0)
        XCTAssertEqual(track.end, 6.5)
        XCTAssertEqual(track.samples.count, 13)
        XCTAssertEqual(track.drift.centre, 0, "the line under it does not make the sign move")

        // Seen every other frame, it does not make a second, overlapping track.
        let flicker = [0.5, 1.5, 2.5].map { seen($0, "50% OFF", under, 0.3) }
        let flickering = ScreenTextTracker.tracks(from: [0, 0.5, 1, 1.5, 2, 2.5, 3].map { seen($0, "SALE", sign, 1) } + flicker)
        XCTAssertEqual(flickering.count, 1)
        XCTAssertEqual(try XCTUnwrap(flickering.first).samples.count, 7)
    }

    func testAnUnsureLineNeverMakesOneTextOfTwoSureOnes() {
        let upper = Box(x: 0.1, y: 0.1, width: 0.3, height: 0.05)
        let lower = Box(x: 0.1, y: 0.22, width: 0.3, height: 0.05)
        // Close to both (gaps 0.01), while they are too far apart for one block (0.07).
        let between = Box(x: 0.1, y: 0.16, width: 0.3, height: 0.05)
        let sure = [0, 0.5, 1].flatMap { [seen($0, "SALE", upper), seen($0, "TODAY ONLY", lower)] }
        XCTAssertEqual(ScreenTextTracker.tracks(from: sure).map(\.text), ["SALE", "TODAY ONLY"])
        let tracks = ScreenTextTracker.tracks(from: sure + [0, 0.5, 1].map { seen($0, "50% OFF", between, 0.3) })
        XCTAssertEqual(tracks.map(\.text), ["SALE\n50% OFF", "TODAY ONLY"], "it joins the first of them only")
        XCTAssertEqual(tracks.map(\.samples.count), [3, 3])
    }

    func testAnUnsureReadingNeverTakesASureTextsTrack() {
        // The sure "OPEN" moves half its width; an unsure "OPEN", read twice,
        // takes the half it left. Both overlap the last box as much (IoU 0.5)
        // and are as alike, and do not touch each other.
        let wide = Box(x: 0.125, y: 0.5, width: 0.5, height: 0.0625)
        let left = Box(x: 0.125, y: 0.5, width: 0.25, height: 0.0625)
        let right = Box(x: 0.375, y: 0.5, width: 0.25, height: 0.0625)
        let tracks = ScreenTextTracker.tracks(from: [
            seen(0, "OPEN", wide),
            seen(0.5, "OPEN", right), seen(0.5, "OPEN", left, 0.3),
            seen(1, "OPEN", right), seen(1, "OPEN", left, 0.3),
        ])
        XCTAssertEqual(tracks.count, 2)
        let sure = tracks.first { $0.samples.first?.time == 0 }
        XCTAssertEqual(sure?.samples.map(\.box), [wide, right, right], "the sure text stays one track")
        XCTAssertEqual(tracks.first { $0 != sure }?.samples.map(\.box), [left, left])
    }

    // MARK: Pieces of one text (2026-12-14)

    /// The カンサイねこ card as read there: the name line sure in every
    /// reading, the line under it sure only in the reading at 39 s, read
    /// every 1.5 s and filled in between.
    private func kansaiCard() -> [ScreenTextObservation] {
        let names: [Double: Box] = [
            37.5: Box(x: 0.060, y: 0.785, width: 0.265, height: 0.079),
            39.0: Box(x: 0.060, y: 0.785, width: 0.263, height: 0.074),
            40.5: Box(x: 0.060, y: 0.783, width: 0.265, height: 0.078),
            42.0: Box(x: 0.060, y: 0.783, width: 0.263, height: 0.078),
        ]
        let voice = Box(x: 0.050, y: 0.886, width: 0.205, height: 0.073)
        return stride(from: 37.5, through: 42.0, by: 0.5).flatMap { time -> [ScreenTextObservation] in
            let reading = names.keys.filter { $0 <= time }.max() ?? 37.5
            let read = time == reading
            return [
                seen(time, "カンサイねこ", names[reading] ?? voice, 0.5, read: read),
                seen(time, "Cv 清水彩香", time == 42 ? Box(x: 0.050, y: 0.888, width: 0.204, height: 0.073) : voice,
                     reading == 39 ? 0.5 : 0.3, read: read),
            ]
        }
    }

    func testANameCardWhoseSecondLineTurnsSureAndBackIsOneTrack() throws {
        let tracks = ScreenTextTracker.tracks(from: kansaiCard(), frameInterval: 0.5)
        XCTAssertEqual(tracks.map(\.text), ["カンサイねこ\nCv 清水彩香"], "one track, not three back to back")
        let card = try XCTUnwrap(tracks.first)
        XCTAssertEqual(card.start, 37.5)
        XCTAssertEqual(card.end, 42.5)
        XCTAssertEqual(card.samples.map(\.time), stride(from: 37.5, through: 42.0, by: 0.5).map { $0 })
        XCTAssertEqual(card.meanConfidence, (7 * 0.4 + 3 * 0.5) / 10, accuracy: 1e-12)
        XCTAssertLessThan(card.drift.centre, 0.01, "a line turning sure does not make the card move")
        XCTAssertLessThan(card.drift.heightChange, 0.1)
        XCTAssertLessThanOrEqual(card.drift.centre, ScreenTextConstants.standard.movingCentreDrift)
        XCTAssertEqual(ScreenTextTracker.tracks(from: kansaiCard().reversed(), frameInterval: 0.5), tracks)

        var unjoined = ScreenTextConstants.standard
        unjoined.joinBoxIoU = .infinity
        XCTAssertEqual(
            ScreenTextTracker.tracks(from: kansaiCard(), constants: unjoined, frameInterval: 0.5).map(\.start), [37.5, 39, 40.5],
            "linking alone cuts it where the line under the name turns sure and back"
        )
    }

    func testPiecesInDifferentPlacesStayApart() {
        // The same card, then the same text lower down, back to back.
        let lower = kansaiCard().map { observation -> ScreenTextObservation in
            var moved = observation
            moved.time += 5
            moved.box.y -= 0.3
            return moved
        }
        let tracks = ScreenTextTracker.tracks(from: kansaiCard() + lower, frameInterval: 0.5)
        XCTAssertEqual(tracks.map(\.start), [37.5, 42.5])
        XCTAssertEqual(tracks.map(\.end), [42.5, 47.5])

        // Two of one text at the same time, side by side, are two.
        let side = Box(x: 0.6, y: 0.1, width: 0.3, height: 0.05)
        let two = ScreenTextTracker.tracks(from: [0, 0.5, 1].flatMap { [seen($0, "EXIT", sign), seen($0, "EXIT", side)] })
        XCTAssertEqual(two.map(\.samples.count), [3, 3])
    }

    func testPiecesTooFarApartInTimeStayApart() {
        // A card whose line under it turns sure after a gap longer than a track survives.
        let before = [0, 0.5].flatMap { [seen($0, "NAME", sign, 0.5), seen($0, "voice", Box(x: 0.1, y: 0.16, width: 0.3, height: 0.05), 0.3)] }
        let after = [1.6, 2.1].flatMap { [seen($0, "NAME", sign, 0.5), seen($0, "voice", Box(x: 0.1, y: 0.16, width: 0.3, height: 0.05), 0.5)] }
        let tracks = ScreenTextTracker.tracks(from: before + after)
        XCTAssertEqual(tracks.map(\.text), ["NAME\nvoice", "NAME\nvoice"])
        XCTAssertEqual(tracks.map(\.start), [0, 1.6])
    }

    func testAChainOfPiecesIsOneTrack() throws {
        // The line under the name turns sure, unsure, sure and unsure again:
        // five pieces back to back, each shorter than linking would bridge.
        let voice = Box(x: 0.1, y: 0.16, width: 0.3, height: 0.05)
        let times = stride(from: 0.0, through: 4.5, by: 0.5).map { $0 }
        let observations = times.flatMap { time -> [ScreenTextObservation] in
            [seen(time, "NAME", sign, 0.5), seen(time, "voice", voice, Int(time) % 2 == 1 ? 0.5 : 0.3)]
        }
        let tracks = ScreenTextTracker.tracks(from: observations, frameInterval: 0.5)
        XCTAssertEqual(tracks.count, 1)
        let track = try XCTUnwrap(tracks.first)
        XCTAssertEqual(track.text, "NAME\nvoice")
        XCTAssertEqual(track.start, 0)
        XCTAssertEqual(track.end, 5)
        XCTAssertEqual(track.samples.count, 10)
        XCTAssertEqual(track.drift.centre, 0, accuracy: 1e-12)

        var unjoined = ScreenTextConstants.standard
        unjoined.joinBoxIoU = .infinity
        XCTAssertEqual(ScreenTextTracker.tracks(from: observations, constants: unjoined).map(\.start), [0, 1, 2, 3, 4])
    }

    func testTheWeightedMajorityReadsJoinedPieces() throws {
        // Three pieces; the misreading is the heavier in the first only.
        let voice = Box(x: 0.1, y: 0.16, width: 0.3, height: 0.05)
        func card(_ time: Double, _ name: String, voiceSure: Bool) -> [ScreenTextObservation] {
            [seen(time, name, sign, 0.5), seen(time, "voice", voice, voiceSure ? 0.5 : 0.3)]
        }
        let tracks = ScreenTextTracker.tracks(from: card(0, "NAME0", voiceSure: false) + card(0.5, "NAME0", voiceSure: false)
            + card(1, "NAME", voiceSure: true) + card(1.5, "NAME", voiceSure: true)
            + card(2, "NAME", voiceSure: false))
        XCTAssertEqual(tracks.map(\.text), ["NAME\nvoice"], "0.5 + 0.5 + 0.4 against 0.4 + 0.4")
        XCTAssertEqual(try XCTUnwrap(tracks.first).samples.count, 5)
    }

    func testALineTurningSureInATrackThatIsNotCutDoesNotMoveIt() throws {
        // Three lines standing still; the first two always sure, the third
        // turning sure and back. The sure lines' box grows down and shrinks
        // (centre 0.155 / 0.185), still overlapping enough to link, so the
        // track is never cut: the drift is the whole block's, which is still.
        let lines = (0..<3).map { Box(x: 0.1, y: 0.1 + 0.06 * Double($0), width: 0.3, height: 0.05) }
        let times = stride(from: 0.0, through: 2.5, by: 0.5).map { $0 }
        let observations = times.enumerated().flatMap { frame, time -> [ScreenTextObservation] in
            [seen(time, "NAME", lines[0]), seen(time, "title", lines[1]),
             seen(time, "voice", lines[2], frame % 2 == 1 ? 0.5 : 0.3)]
        }
        var unjoined = ScreenTextConstants.standard
        unjoined.joinBoxIoU = .infinity
        XCTAssertEqual(
            ScreenTextTracker.tracks(from: observations, constants: unjoined, frameInterval: 0.5).map(\.samples.count), [6],
            "linking alone keeps it one track"
        )
        let tracks = ScreenTextTracker.tracks(from: observations, frameInterval: 0.5)
        XCTAssertEqual(tracks.map(\.text), ["NAME\ntitle\nvoice"])
        let track = try XCTUnwrap(tracks.first)
        XCTAssertEqual(track.samples.count, 6)
        XCTAssertEqual(track.drift.centre, 0, accuracy: 1e-12, "not the sure lines' 0.015")
        XCTAssertEqual(track.drift.heightChange, 0, accuracy: 1e-12)
    }

    func testSureTextsWithoutPiecesAreAsBefore() {
        // Every line sure: linking already gives these tracks; joining leaves them.
        let lower = Box(x: 0.1, y: 0.3, width: 0.3, height: 0.05)
        let observations = [0, 0.5, 1, 1.5].flatMap { [seen($0, "OPEN", sign), seen($0, "EXIT", lower, 0.7)] }
            + [3, 3.5].map { seen($0, "OPEN", sign) }
            + [4, 4.5].map { seen($0, "SALE", sign, 0.6) }
        let tracks = ScreenTextTracker.tracks(from: observations, frameInterval: 0.5)
        XCTAssertEqual(tracks.map(\.text), ["OPEN", "EXIT", "OPEN", "SALE"])
        XCTAssertEqual(tracks.map(\.start), [0, 0, 3, 4])
        XCTAssertEqual(tracks.map(\.end), [2, 2, 4, 5])
        XCTAssertEqual(tracks.map(\.samples.count), [4, 4, 2, 2])
        XCTAssertEqual(tracks.map(\.drift), Array(repeating: ScreenTextTrack.Drift(), count: 4))
    }
}
