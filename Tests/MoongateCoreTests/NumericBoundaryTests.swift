import XCTest
@testable import MoongateCore

final class NumericBoundaryTests: XCTestCase {
    func testParserRestartsMissingIndicesAfterLargestExplicitIndex() {
        let raw = """
        \(Int.max)
        00:00:01,000 --> 00:00:02,000
        Largest index

        00:00:03,000 --> 00:00:04,000
        Missing index

        7
        00:00:05,000 --> 00:00:06,000
        Explicit index

        00:00:07,000 --> 00:00:08,000
        Following index
        """

        let cues = parseSRT(raw)

        XCTAssertEqual(cues.map(\.index), [Int.max, 1, 7, 8])
        XCTAssertEqual(cues.map(\.text), ["Largest index", "Missing index", "Explicit index", "Following index"])
    }

    func testFormatterBoundsUnsafeTimesToExistingTwoDigitHourFormat() {
        let cases: [(Double, String)] = [
            (-1, "00:00:00,000"),
            (-.infinity, "00:00:00,000"),
            (.nan, "00:00:00,000"),
            (0.0005, "00:00:00,001"),
            (359_999.999, "99:59:59,999"),
            (359_999.9996, "99:59:59,999"),
            (1e20, "99:59:59,999"),
            (.greatestFiniteMagnitude, "99:59:59,999"),
            (.infinity, "99:59:59,999"),
        ]

        for (seconds, expected) in cases {
            XCTAssertEqual(secondsToSRTTime(seconds), expected, "seconds: \(seconds)")
            XCTAssertEqual(SubtitleFormats.srtTime(fromSeconds: seconds), expected, "public entry, seconds: \(seconds)")
        }
    }

    func testTimeParserRejectsNonFiniteAndUnsupportedHourValues() {
        // Existing SRT/VTT time-line parsers support one or two hour digits.
        for time in ["00:00:NaN", "00:00:inf", "00:00:1e20", "100:00:00,000", "\(Int.max):00:00,000"] {
            XCTAssertNil(srtTimeToSeconds(time), time)
            XCTAssertNil(SubtitleFormats.seconds(fromSRTTime: time), time)
        }
        XCTAssertEqual(srtTimeToSeconds("99:59:59,999"), 359_999.999)
    }

    /// The Mac has no separate mobile document any more; subtitle cleaning goes through
    /// `cleanCues`, which reads times with the same bounded parser.
    func testCleaningDropsUnsupportedNumericTimes() {
        let cues = [
            SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:02,000", text: "Valid speech."),
            SubtitleCue(index: 2, start: "00:00:1e20", end: "00:00:1e20", text: "Invalid time."),
        ]

        let cleaned = cleanCues(cues)

        XCTAssertEqual(cleaned.map(\.text), ["Valid speech."])
        XCTAssertEqual(cleaned.first?.start, "00:00:01,000")
        XCTAssertEqual(cleaned.first?.end, "00:00:02,000")
    }

    func testCleaningReturnsNoCuesForUnsupportedNumericTimes() {
        let cues = [
            SubtitleCue(index: 1, start: "100:00:00,000", end: "100:00:01,000", text: "Unsupported hour."),
        ]

        XCTAssertTrue(cleanCues(cues).isEmpty)
    }

    func testASRMapperDropsUnsupportedWordTimesBeforePlanning() {
        let transcript = makeTranscript(words: [
            ASRWord(text: "Valid speech.", startSeconds: 1, endSeconds: 2),
            ASRWord(text: "Unsupported onset.", startSeconds: 1e20, endSeconds: 1e20),
            ASRWord(text: "Unsupported end.", startSeconds: 2, endSeconds: 1e20),
            ASRWord(text: "Infinite end.", startSeconds: 2, endSeconds: .infinity),
        ])

        XCTAssertEqual(ASRTranscriptMapper.sourceFragments(from: transcript).map(\.text), ["Valid speech."])
        XCTAssertEqual(ASRTranscriptMapper.sourceCues(from: transcript).map(\.text), ["Valid speech."])
    }

    func testASRMapperRejectsUnsupportedDurationBeforePlanning() {
        for duration in [Double.nan, .infinity, -.infinity, -1, 360_000, 1e20] {
            let transcript = makeTranscript(
                words: [ASRWord(text: "Valid speech.", startSeconds: 1, endSeconds: 2)],
                duration: duration
            )

            XCTAssertTrue(ASRTranscriptMapper.sourceCues(from: transcript).isEmpty, "duration: \(duration)")
        }
    }

    func testASRMapperPreservesSupportedLongVideoTimes() {
        let transcript = makeTranscript(
            words: [ASRWord(text: "Late speech.", startSeconds: 359_990, endSeconds: 359_991)],
            duration: 359_999.999
        )

        let cues = ASRTranscriptMapper.sourceCues(from: transcript)

        XCTAssertEqual(cues.map(\.text), ["Late speech."])
        XCTAssertEqual(cues.first?.start, "99:59:50,000")
    }

    func testASRMapperIgnoresUnsupportedSilenceTimes() throws {
        let transcript = makeTranscript(words: [ASRWord(text: "Valid speech.", startSeconds: 1, endSeconds: 2)])
        let constructed = ASRAudioActivity(silenceRanges: [
            ASRAudioActivityRange(startSeconds: 0, endSeconds: 1e20),
        ])
        let decoded = try JSONDecoder().decode(
            ASRAudioActivity.self,
            from: Data(#"{"silenceRanges":[{"startSeconds":0,"endSeconds":1e20}]}"#.utf8)
        )

        for activity in [constructed, decoded] {
            XCTAssertTrue(activity.silenceRanges.isEmpty)
            let cues = ASRTranscriptMapper.sourceCues(from: transcript, profile: .lyrics, audioActivity: activity)

            XCTAssertEqual(cues.map(\.text), ["Valid speech."])
            XCTAssertEqual(cues.first?.start, "00:00:01,000")
        }
    }

    func testAudioActivityStillRoundTripsSupportedRanges() throws {
        let activity = ASRAudioActivity(silenceRanges: [ASRAudioActivityRange(startSeconds: 1, endSeconds: 2)])
        let decoded = try JSONDecoder().decode(ASRAudioActivity.self, from: JSONEncoder().encode(activity))
        XCTAssertEqual(decoded, activity)
    }

    private func makeTranscript(words: [ASRWord], duration: Double? = nil) -> ASRTranscript {
        ASRTranscript(
            id: "numeric-boundary",
            languageCode: "en",
            durationSeconds: duration,
            words: words,
            sourceModelID: "whisper.cpp:small-q5_1"
        )
    }
}
