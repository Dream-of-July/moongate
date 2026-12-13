import XCTest
@testable import MoongateCore

final class ScreenTextTrackerTests: XCTestCase {
    private typealias Box = ScreenTextBox

    private func seen(_ time: Double, _ text: String, _ box: Box, _ confidence: Double = 0.9) -> ScreenTextObservation {
        ScreenTextObservation(time: time, text: text, box: box, confidence: confidence)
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
}
