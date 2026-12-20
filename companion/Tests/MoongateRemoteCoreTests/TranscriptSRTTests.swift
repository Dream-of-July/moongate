import Foundation
import XCTest
@testable import MoongateRemoteCore

final class TranscriptSRTTests: XCTestCase {
    private func track(_ cues: [RemoteCue]) -> RemoteSubtitles {
        RemoteSubtitles(originalLanguage: "en", targetLanguage: "zh-Hans", cues: cues)
    }

    func testBilingualUTF8MatchesVisibleOrderTimingAndNoSpeakerMetadata() throws {
        let cues = track([
            RemoteCue(start: 0, end: 1, original: "\n "),
            RemoteCue(start: 2.012, end: 59.9998, original: "Speaker 2: Hello 🌍", translation: "说话人2：你好🌍"),
            RemoteCue(start: 3_600.2398, end: 3_603.456, original: "Where?\r\n\r\nHere."),
        ])
        let data = try TranscriptSRT.data(subtitles: cues, mode: .bilingual)
        let expected = "1\r\n00:00:02,012 --> 00:01:00,000\r\n你好🌍\r\nHello 🌍\r\n\r\n"
            + "2\r\n01:00:00,240 --> 01:00:03,456\r\nWhere?\r\nHere.\r\n\r\n"
        XCTAssertEqual(data, Data(expected.utf8))
    }

    func testOriginalAndTranslationModesMatchTranscriptIncludingFallback() throws {
        let cues = track([RemoteCue(start: 0.125, end: 1, original: "Left", translation: "左"),
                          RemoteCue(start: 1, end: 4, original: "Right")])
        let original = String(decoding: try TranscriptSRT.data(subtitles: cues, mode: .original), as: UTF8.self)
        let translated = String(decoding: try TranscriptSRT.data(subtitles: cues, mode: .translation), as: UTF8.self)
        XCTAssertTrue(original.contains("\r\nLeft\r\n"))
        XCTAssertFalse(original.contains("左"))
        XCTAssertTrue(translated.contains("\r\n左\r\n"))
        XCTAssertFalse(translated.contains("Left"))
        XCTAssertTrue(translated.contains("\r\nRight\r\n"))
    }

    func testSameLanguageIsNotRepeated() throws {
        let cues = track([RemoteCue(start: 0, end: 1, original: "OK", translation: "OK")])
        XCTAssertEqual(String(decoding: try TranscriptSRT.data(subtitles: cues, mode: .bilingual), as: UTF8.self),
                       "1\r\n00:00:00,000 --> 00:00:01,000\r\nOK\r\n\r\n")
    }

    func testOffAndEmptyDoNotCreateBlankExport() {
        let text = track([RemoteCue(start: 0, end: 1, original: "Hi")])
        for (packet, selection) in [(text, SubtitleMode.off), (track([]), .bilingual),
                                    (track([RemoteCue(start: 0, end: 1, original: " \r\n")]), .original)] {
            XCTAssertThrowsError(try TranscriptSRT.data(subtitles: packet, mode: selection)) {
                XCTAssertEqual($0 as? TranscriptSRT.Failure, .noText)
            }
        }
    }

    func testInvalidTimingCannotTrapOrCreateInventedOrPartialCues() {
        for (start, end) in [(Double.nan, 2.0), (0, .infinity), (1, 0), (-1, 0), (1, 1.00001), (1, .greatestFiniteMagnitude)] {
            let cues = track([RemoteCue(start: 0, end: 1, original: "valid"), RemoteCue(start: start, end: end, original: "bad")])
            XCTAssertThrowsError(try TranscriptSRT.data(subtitles: cues, mode: .original)) {
                XCTAssertEqual($0 as? TranscriptSRT.Failure, .invalidTime)
            }
        }
    }

    func testIndependentFilenamesUTF8FileContentsAndReleaseCleanup() throws {
        let source = track([RemoteCue(start: 0, end: 2, original: "原创\n字幕")])
        let title = "..// bad:\u{0000}🎬" + String(repeating: "長", count: 300)
        let first = try TranscriptSRT.File(subtitles: source, mode: .original, title: title)
        var second: TranscriptSRT.File? = try TranscriptSRT.File(subtitles: source, mode: .original, title: title)
        let secondURL = try XCTUnwrap(second?.url)
        XCTAssertNotEqual(first.url, secondURL)
        XCTAssertTrue(first.url.isFileURL)
        XCTAssertEqual(first.url.pathExtension, "srt")
        XCTAssertLessThanOrEqual(first.url.lastPathComponent.utf8.count, 194)
        XCTAssertFalse(first.url.lastPathComponent.hasPrefix("."))
        XCTAssertEqual(try Data(contentsOf: first.url), try TranscriptSRT.data(subtitles: source, mode: .original))
        XCTAssertEqual(TranscriptSRT.filename(" ... / "), "字幕.srt")
        second = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path))
    }
}
