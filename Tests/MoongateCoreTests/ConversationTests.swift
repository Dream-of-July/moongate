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

    func testUnknownCellsBetweenMatchingRolesDoNotBorrowThePreviousVoice() {
        let tick = 10.0 / 589
        var turns: [Conversation.Turn] = []
        let roles = Array<Int?>(repeating: 7, count: 4) + Array<Int?>(repeating: nil, count: 6)
            + Array<Int?>(repeating: 7, count: 4) + Array<Int?>(repeating: 2, count: 4)
        Conversation.appendObservedTurns(roles, offset: 0, duration: 18 * tick, into: &turns)
        XCTAssertEqual(turns.map(\.voice), [7, 7, 2])
        guard turns.count == 3 else { return }
        XCTAssertEqual(turns[0].end, 4 * tick, accuracy: 1e-9)
        XCTAssertEqual(turns[1].start, 10 * tick, accuracy: 1e-9)
        // This entire 100-ms short cue lies in cells with no exclusive role.
        XCTAssertNil(Conversation.speaker(turns, from: 4 * tick, to: 10 * tick))
        XCTAssertNil(Conversation.speaker(turns, from: 13 * tick, to: 15 * tick))
        // Directly observed short replies still pass, without moving text or
        // allowing the first speaker to extend into the second.
        XCTAssertEqual(Conversation.speaker(turns, from: 14 * tick, to: 18 * tick), 2)
        XCTAssertEqual(Conversation.speaker(turns, from: 10 * tick, to: 14 * tick), 7)
    }

    func testTrailingUnknownCellsCannotBridgeBlocksButContinuousVoiceCan() {
        let tick = 10.0 / 589
        let start = Array<Int?>(repeating: 3, count: 585) + Array<Int?>(repeating: nil, count: 4)
        let next = Array<Int?>(repeating: 3, count: 5)
        var cut: [Conversation.Turn] = []
        Conversation.appendObservedTurns(start, offset: 0, duration: 10, into: &cut)
        Conversation.appendObservedTurns(next, offset: 10, duration: 4.5 * tick, into: &cut)
        XCTAssertEqual(cut.map(\.voice), [3, 3])
        guard cut.count == 2 else { return }
        XCTAssertEqual(cut[1].end, 10 + 4.5 * tick, accuracy: 1e-9, "The final partial cell is still clamped")
        XCTAssertNil(Conversation.speaker(cut, from: 585 * tick, to: 10))

        var contiguous: [Conversation.Turn] = []
        Conversation.appendObservedTurns(Array<Int?>(repeating: 3, count: 589), offset: 0, duration: 10, into: &contiguous)
        Conversation.appendObservedTurns(next, offset: 10, duration: 4.5 * tick, into: &contiguous)
        XCTAssertEqual(contiguous.map(\.voice), [3])
        XCTAssertEqual(Conversation.speaker(contiguous, from: 9.95, to: 10.02), 3)
    }

    func testGeneratedSidecarKeepsAnUnknownReplyNeutralAcrossReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let srt = folder.appendingPathComponent("question.zh.srt")
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt)
        let tick = 10.0 / 589
        var turns: [Conversation.Turn] = []
        let roles = Array<Int?>(repeating: 8, count: 6) + Array<Int?>(repeating: nil, count: 4)
            + Array<Int?>(repeating: 8, count: 6) + Array<Int?>(repeating: 3, count: 6)
        Conversation.appendObservedTurns(roles, offset: 0, duration: 22 * tick, into: &turns)
        let original = SubtitleDocument(targetLanguage: "zh", style: .bilingual, cues: [
            .init(start: 0, end: 6 * tick, original: "Is that right?", translation: "是这样吗？"),
            .init(start: 6 * tick, end: 10 * tick, original: "Huh?", translation: "嗯？"),
            .init(start: 16 * tick, end: 22 * tick, original: "Yes.", translation: "对。"),
        ])
        try original.encodedData().write(to: sidecar)
        try Conversation.save(turns, beside: srt)
        let reopened = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf: sidecar)))
        XCTAssertEqual(reopened.cues.map(\.voice), [8, nil, 3])
        XCTAssertEqual(reopened.cues.map(\.start), original.cues.map(\.start))
        XCTAssertEqual(reopened.cues.map(\.end), original.cues.map(\.end))
        XCTAssertEqual(reopened.cues.map(\.original), original.cues.map(\.original))
        XCTAssertEqual(reopened.cues.map(\.translation), original.cues.map(\.translation))
        XCTAssertEqual(SubtitleExport.srt(reopened, content: .bilingual), SubtitleExport.srt(original, content: .bilingual))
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
