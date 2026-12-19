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

    func testAThinKnownTurnDoesNotAssignTheWholeCue() {
        let turns: [Conversation.Turn] = [
            .init(start: 1, end: 1.23, voice: 9),
            .init(start: 1.23, end: 6, voice: -1),
            .init(start: 6, end: 7, voice: 2)
        ]
        // Analyzer can omit unknown intervals altogether; their absence
        // cannot make the first 230 ms the speaker of this whole 5 s cue.
        XCTAssertNil(Conversation.speaker([turns[0], turns[2]], from: 1, to: 6))
        XCTAssertNil(Conversation.speaker(turns, from: 1, to: 6))
        XCTAssertNil(Conversation.speaker(turns, from: 2, to: 3))
        XCTAssertNil(Conversation.speaker(turns, from: 6, to: .infinity))
        XCTAssertEqual(Conversation.speaker(turns, from: 1, to: 1.23), 9)
        XCTAssertEqual(Conversation.speaker(turns, from: 6, to: 7), 2)
    }

    func testSavedSubtitleDocumentLeavesThinRoleUnknownAndExportUntouched() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-role-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let srt = directory.appendingPathComponent("translation.zh.srt")
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt)
        let original = SubtitleDocument(targetLanguage: "zh", style: .bilingual, cues: [
            .init(start: 1, end: 6, original: "First line", translation: "第一句"),
            .init(start: 6, end: 7, original: "Second line", translation: "第二句")
        ])
        try original.encodedData().write(to: sidecar)
        try Conversation.save([.init(start: 1, end: 1.23, voice: 9),
                               .init(start: 6, end: 7, voice: 2)], beside: srt)
        let saved = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf: sidecar)))
        XCTAssertEqual(saved.cues.map(\.voice), [nil, 2])
        XCTAssertEqual(saved.cues.map(\.original), original.cues.map(\.original))
        XCTAssertEqual(SubtitleExport.srt(saved, content: .bilingual), SubtitleExport.srt(original, content: .bilingual))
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
