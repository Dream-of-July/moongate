import Foundation
import XCTest
@testable import MoongateCore

/// CJK punctuation joins the fragment before it; a word head cut off by a pause moves after it.
/// Synthetic fragments only.
final class LocalASRWordCutTests: XCTestCase {
    private func f(_ text: String, _ start: Double, _ end: Double) -> SubtitleCueSourceFragment {
        SubtitleCueSourceFragment(startSeconds: start, endSeconds: end, text: text)
    }

    private func plan(_ fragments: [SubtitleCueSourceFragment], profile: SubtitleTimingProfile = .speech) -> [SubtitleCue] {
        LocalASRSubtitleTimingPlanner.planCues(from: fragments, transcriptDurationSeconds: 30, profile: profile)
    }

    // MARK: Punctuation

    func testCJKPunctuationJoinsTheFragmentBeforeAndEndsTheSentence() {
        let joined = LocalASRSubtitleTimingPlanner.attachingPunctuationFragments([
            f("今日は", 0.0, 0.6), f("晴れ", 0.6, 1.2), f("。", 1.2, 1.25), f("明日は", 1.4, 2.0)
        ])
        XCTAssertEqual(joined.map(\.text), ["今日は", "晴れ。", "明日は"])
        XCTAssertEqual(joined[1].startSeconds, 0.6)
        XCTAssertEqual(joined[1].endSeconds, 1.2, "the mark takes the fragment's times")

        let cues = plan([
            f("今日は", 0.0, 0.8), f("いい", 0.8, 1.4), f("天気です", 1.4, 2.6), f("。", 2.6, 2.65),
            f("明日も", 2.8, 3.6), f("晴れる", 3.6, 4.4), f("でしょう", 4.4, 5.6)
        ])
        XCTAssertEqual(cues.map(\.text), ["今日はいい天気です。", "明日も晴れるでしょう"])
    }

    func testMarksThatDoNotBelongToCJKTextAreStillDropped() {
        let joined = LocalASRSubtitleTimingPlanner.attachingPunctuationFragments([
            f("？", 0.0, 0.1),           // nothing before it
            f("こんにちは", 0.2, 1.0),
            f("?", 6.0, 9.0),            // alone after a silence: whisper's no-speech mark
            f("hello", 10.0, 10.5),
            f(".", 10.5, 10.6)           // after Latin text
        ])
        XCTAssertEqual(joined.map(\.text), ["？", "こんにちは", "?", "hello", "."])
        let cues = plan([f("？", 0.0, 0.1), f("こんにちは", 0.2, 1.4), f("?", 6.0, 9.0)])
        XCTAssertEqual(cues.map(\.text), ["こんにちは"])
    }

    // MARK: Word head across a pause

    func testWordHeadCutOffByAPauseMovesBeforeTheRestOfTheWord() throws {
        let cues = plan([
            f("これは", 0.0, 0.6), f("スタンプ", 0.6, 1.4), f("カ", 1.4, 1.6),
            f("ード", 2.6, 3.0), f("です", 3.0, 3.6)
        ])
        XCTAssertEqual(cues.map(\.text), ["これはスタンプ", "カードです"])
        let moved = try XCTUnwrap(cues.last?.sourceFragments.first)
        XCTAssertEqual(moved.text, "カ")
        XCTAssertEqual(moved.startSeconds, 2.6 - LocalASRSubtitleTimingPlanner.wordHeadReanchorStepSeconds, accuracy: 1e-9)
        XCTAssertEqual(moved.endSeconds, 2.6, accuracy: 1e-9)
    }

    func testBothPortsAgreeOnAKanjiStemAndAParticle() {
        // 食|べる: a kanji stem cut from its okurigana (the C# port has the same case).
        XCTAssertEqual(
            plan([f("これを", 0.0, 1.2), f("食", 1.2, 1.6), f("べる", 2.6, 3.0), f("です", 3.0, 3.6)]).map(\.text),
            ["これを", "食べるです"]
        )
        // ね|そう is two words: nothing moves.
        XCTAssertEqual(
            plan([f("いい", 0.0, 0.6), f("です", 0.6, 1.2), f("ね", 1.2, 1.5), f("そう", 2.5, 3.0), f("です", 3.0, 3.6)]).map(\.text),
            ["いいですね", "そうです"]
        )
    }

    func testLongHeadsLatinTextAndJapaneseLyricsAreLeftAlone() {
        // Head longer than three characters: the cut stays where the pause is.
        XCTAssertEqual(
            plan([f("これは", 0.0, 0.6), f("スタンプカ", 0.6, 1.6), f("ード", 2.6, 3.0), f("です", 3.0, 3.6)]).map(\.text),
            ["これはスタンプカ", "ードです"]
        )
        // Latin: no CJK word to protect.
        XCTAssertEqual(
            plan([f("this", 0.0, 0.4), f("is", 0.4, 0.6), f("a", 0.6, 0.7), f("test", 1.7, 2.2), f("line", 2.2, 2.6)]).map(\.text),
            ["this is a", "test line"]
        )
    }

    func testConstantsMatchCrossPlatformFixture() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/whisper-timing-constants.json")
        let fixture = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let reanchor = try XCTUnwrap(fixture["wordHeadReanchor"] as? [String: Any])
        XCTAssertEqual(LocalASRSubtitleTimingPlanner.wordHeadReanchorMaxCharacters, (reanchor["maxCharacters"] as? NSNumber)?.intValue)
        XCTAssertEqual(LocalASRSubtitleTimingPlanner.wordHeadReanchorStepSeconds, (reanchor["stepSeconds"] as? NSNumber)?.doubleValue)
        XCTAssertEqual(LocalASRSubtitleTimingPlanner.attachablePunctuation.map(String.init), fixture["cjkAttachablePunctuation"] as? [String])
        XCTAssertEqual(
            LocalASRSubtitleTimingPlanner.attachablePunctuationMaxGapSeconds,
            (fixture["cjkAttachablePunctuationMaxGapSeconds"] as? NSNumber)?.doubleValue
        )
    }
}
