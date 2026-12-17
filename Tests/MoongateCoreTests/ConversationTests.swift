#if os(macOS)
import XCTest
@testable import MoongateCore
final class ConversationTests: XCTestCase {
    func testOverlapIsUnassignedAndBoundariesAreExclusive() {
        let turns = [Conversation.Turn(start: 1, end: 2, voice: 0), .init(start: 2, end: 3, voice: 1)]
        XCTAssertNil(Conversation.speaker(turns, from: 0, to: 1))
        XCTAssertNil(Conversation.speaker(turns, from: 1, to: 3))
        XCTAssertEqual(Conversation.speaker(turns, from: 2, to: 3), 1)
    }

    func testVoiceSurvivesRoundTripWithoutChangingExport() throws {
        var cue = SubtitleDocument.Cue(start: 1, end: 2, original: "Hey", translation: "你好")
        XCTAssertNil(cue.voice)
        cue.voice = 1
        let document = SubtitleDocument(targetLanguage: "zh", style: .bilingual, cues: [cue])
        let stored = try XCTUnwrap(SubtitleDocument.decode(document.encodedData()))
        XCTAssertEqual(stored.cues.first?.voice, 1)
        let srt = SubtitleCue(index: 1, start: "00:00:01,000", end:"00:00:02,000", text:"你好\nHey")
        let tagged = FFmpegBurner.makeASS(cues:[srt], document:stored)
        cue.voice = nil
        let plain = SubtitleDocument(targetLanguage: "zh", style: .bilingual, cues: [cue])
        XCTAssertEqual(tagged, FFmpegBurner.makeASS(cues:[srt], document:plain))
    }
}
#endif
