import Foundation
import XCTest
@testable import MoongateCore

/// whisper's intro/outro boilerplate only counts at an end of the recording. Synthetic lines.
final class SubtitleTimingProfileDetectorEdgeTests: XCTestCase {
    /// 30 punctuated speech cues, 3 s each, with `special` replacing the text of some cues.
    private func lecture(_ special: [Int: String]) -> [SubtitleCue] {
        (0..<30).map { index in
            SubtitleCue(
                index: index + 1,
                start: SubtitleFormats.srtTime(fromSeconds: Double(index) * 3),
                end: SubtitleFormats.srtTime(fromSeconds: Double(index) * 3 + 2.6),
                text: special[index] ?? "きょうはこのきょくのつくりかたをはなします。"
            )
        }
    }

    private func detect(_ cues: [SubtitleCue]) -> SubtitleTimingProfile {
        SubtitleTimingProfileDetector.detect(fileName: "講座 第3回.mp4", cues: cues, languageCode: "ja")
    }

    func testCreditWordsMidVideoAreSpeech() {
        XCTAssertEqual(detect(lecture([:])), .speech)
        XCTAssertEqual(detect(lecture([15: "ここで作詞と作曲を分けて考えます。"])), .speech)
        // One word at each end is not a credit line either.
        XCTAssertEqual(detect(lecture([0: "作詞の話です。", 29: "作曲の話でした。"])), .speech)
    }

    func testCreditLineAtEitherEndIsBoilerplate() {
        XCTAssertEqual(detect(lecture([0: "作詞・作曲 だれか"])), .japaneseLyrics)
        XCTAssertEqual(detect(lecture([1: "作詞 だれか", 2: "編曲 だれか"])), .japaneseLyrics)
        XCTAssertEqual(detect(lecture([28: "作詞 だれか", 29: "作曲 だれか"])), .japaneseLyrics)
        XCTAssertEqual(detect(lecture([27: "作詞 初音ミク"])), .japaneseLyrics)
    }

    func testThanksForWatchingHasTheSameLimit() {
        let thanks = "ご視聴ありがとうございました"
        // Said twice mid-video: speech.
        XCTAssertEqual(detect(lecture([10: thanks, 20: thanks])), .speech)
        // Repeated within one end, or closing the text: boilerplate as before.
        XCTAssertEqual(detect(lecture([0: thanks, 1: thanks])), .japaneseLyrics)
        XCTAssertEqual(detect(lecture([29: thanks])), .japaneseLyrics)
        // A single one at the start is not closing anything.
        XCTAssertEqual(detect(lecture([0: thanks])), .speech)
    }

    func testEdgeCountMatchesCrossPlatformFixture() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/whisper-timing-constants.json")
        let fixture = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let detection = try XCTUnwrap(fixture["profileDetection"] as? [String: Any])
        XCTAssertEqual(SubtitleTimingProfileDetector.creditClusterEdgeCueCount, (detection["creditClusterEdgeCueCount"] as? NSNumber)?.intValue)
        XCTAssertEqual(SubtitleTimingProfileDetector.detectionSpeechOnsetDelaySeconds, (detection["speechOnsetDelaySeconds"] as? NSNumber)?.doubleValue)
        XCTAssertEqual(SubtitleTimingProfileDetector.detectionSpeechHoldToNextSeconds, (detection["speechHoldToNextSeconds"] as? NSNumber)?.doubleValue)
        // The detection pass is the speech profile with only onset and hold frozen.
        let detectionThresholds = SubtitleTimingProfileDetector.detectionThresholds
        XCTAssertEqual(
            detectionThresholds.with(onsetDelaySeconds: WhisperCueRetimer.onsetDelaySeconds, holdToNextSeconds: WhisperCueRetimer.holdToNextSeconds),
            LocalASRSubtitleTimingPlanner.thresholds(for: .speech)
        )
    }
}
