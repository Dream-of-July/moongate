import Foundation
import XCTest
@testable import MoongateRemoteCore

final class TranscriptPresentationTests: XCTestCase {
    private func line(_ start: Double, _ end: Double, _ voice: Int?, _ text: String) -> RemoteCue {
        var cue = RemoteCue(start: start, end: end, original: text)
        cue.voice = voice
        return cue
    }

    private func packet(_ cues: [RemoteCue]) -> RemoteSubtitles {
        RemoteSubtitles(originalLanguage: "en", targetLanguage: "zh-Hans", cues: cues)
    }

    func testOriginalFallbackAndNearbyMandarinReplyStayInTheirOwnLanesAndWindows() throws {
        // The Mac sends an exact original and no translation after rejecting
        // an invented contrast. The next independently labeled reply is valid.
        let first = line(36, 36.4, 3, "I agree with her.")
        var reply = line(36.55, 36.95, 0, "Huh?")
        reply.translation = "嗯？"
        let unknown = line(37, 37.6, nil, "Unassigned")
        let original = packet([first, reply, unknown])
        let reopened = try RemoteJSON.decoder.decode(RemoteSubtitles.self, from: RemoteJSON.encoder.encode(original))
        let portrait = TranscriptPresentation(subtitles: reopened, usesTrackSpeakerRoles: true)
        let borrowed = TranscriptPresentation(subtitles: reopened, usesTrackSpeakerRoles: false)

        for mode in [SubtitleMode.bilingual, .translation, .original] {
            XCTAssertEqual(mode.lines(for: first), [.init(role: .main, text: "I agree with her.")])
        }
        XCTAssertEqual(SubtitleMode.bilingual.lines(for: reply), [
            .init(role: .main, text: "嗯？"), .init(role: .secondary, text: "Huh?"),
        ])
        XCTAssertEqual(SubtitleMode.translation.lines(for: reply), [.init(role: .main, text: "嗯？")])
        XCTAssertEqual(SubtitleMode.original.lines(for: reply), [.init(role: .main, text: "Huh?")])
        XCTAssertNil(reopened.index(at: 36.4))
        XCTAssertNil(reopened.index(at: 36.549))
        XCTAssertEqual(reopened.index(at: 36.55), 1)
        XCTAssertEqual(reopened.index(at: 36.949), 1)
        XCTAssertNil(reopened.index(at: 36.95))
        XCTAssertEqual(portrait.row(at: 1)?.lane, .second, "Reopen/scroll may encounter the reply first.")
        XCTAssertEqual(portrait.row(at: 0)?.lane, .first)
        XCTAssertEqual(portrait.row(at: 2)?.lane, .unassigned)
        XCTAssertEqual(portrait.row(at: 1)?.cue.translation, "嗯？")
        XCTAssertNil(portrait.row(at: 0)?.cue.translation)
        XCTAssertEqual(borrowed.row(at: 1)?.lane, .unassigned)
    }

    func testFirstTwoAppearanceSidesStayStableAcrossReadingOrderAndReopen() throws {
        let track = packet([
            line(0, 0.5, nil, "Unassigned"),
            line(1, 2, 3, "First, even though its ID is larger."),
            line(2, 2.4, 0, "Mm?"),
            line(3, 3.4, 1, "A third speaker"),
            line(4, 4.4, -1, "Legacy unknown"),
            line(5, 5.4, 3, "First again"),
            line(6, 6.4, 0, "Second again")
        ])
        let show = TranscriptPresentation(subtitles: track, usesTrackSpeakerRoles: true)
        let expected: [TranscriptPresentation.Lane] = [.unassigned, .first, .second, .unassigned, .unassigned, .first, .second]
        XCTAssertEqual(track.secondVoice, 0, "Existing first-appearance policy, not ID ordering.")
        XCTAssertEqual(track.cues.indices.map { show.row(at: $0)?.lane }, expected.map(Optional.some))
        for at in [6, 0, 5, 2, 4, 1, 3, 2] {
            XCTAssertEqual(show.row(at: at)?.lane, expected[at])
            XCTAssertEqual(show.row(at: at)?.cue, track.cues[at])
        }
        XCTAssertNil(show.row(at: -1))
        XCTAssertNil(show.row(at: track.cues.count))
        let read = try RemoteJSON.decoder.decode(RemoteSubtitles.self, from: RemoteJSON.encoder.encode(track))
        let reopened = TranscriptPresentation(subtitles: read, usesTrackSpeakerRoles: true)
        XCTAssertNotEqual(show.id, reopened.id)
        XCTAssertEqual(track.cues.indices.map { reopened.row(at: $0)?.lane }, expected.map(Optional.some))
    }

    func testInvalidWindowsAndConflictingEqualStartsCannotSetAnOrder() {
        let cues = [
            line(0, 0, 2, "Invalid empty window"),
            line(1, 1.2, 0, "Unresolved simultaneous opening A"),
            line(1, 1.3, 1, "Unresolved simultaneous opening B"),
            line(2, 2.5, 3, "First unambiguous Role"),
            line(3, 3.5, 1, "Second unambiguous Role"),
            line(4, 4.5, 0, "Not one of the first two valid roles"),
            line(5, .infinity, 1, "Invalid infinite window"),
            line(-1, 0, 2, "Invalid negative window"),
            line(6, 5, 2, "Invalid reversed window")
        ]
        for source in [cues, Array(cues.reversed())] {
            let track = packet(source)
            let show = TranscriptPresentation(subtitles: track, usesTrackSpeakerRoles: true)
            XCTAssertEqual(track.secondVoice, 1)
            let actual = Dictionary(uniqueKeysWithValues: track.cues.indices.compactMap { position in
                show.row(at: position).map { ($0.cue.original, $0.lane) }
            })
            XCTAssertEqual(actual["First unambiguous Role"], .first)
            XCTAssertEqual(actual["Second unambiguous Role"], .second)
            for cue in cues where !cue.original.hasSuffix(" Role") {
                XCTAssertEqual(actual[cue.original], .unassigned, cue.original)
            }
        }
    }

    func testReplacementAndBorrowedOrStandaloneTextDoNotCarryAnOldLane() {
        let previous = packet([line(1, 1.3, 3, "Old A"), line(2, 3, 0, "Old B")])
        let replacement = packet([line(1, 1.3, 0, "New A"), line(2, 3, 3, "New B")])
        let old = TranscriptPresentation(subtitles: previous, usesTrackSpeakerRoles: true)
        let current = TranscriptPresentation(subtitles: replacement, usesTrackSpeakerRoles: true)
        // Same clock and both old IDs are not the same presentation.
        XCTAssertNotEqual(old.id, current.id)
        XCTAssertEqual(old.row(at: 1)?.cue.original, "Old B")
        XCTAssertEqual(old.row(at: 1)?.cue.voice, 0)
        XCTAssertEqual(old.row(at: 1)?.lane, .second)
        XCTAssertEqual(current.row(at: 1)?.cue.original, "New B")
        XCTAssertEqual(current.row(at: 1)?.cue.voice, 3)
        XCTAssertEqual(current.row(at: 1)?.lane, .second)

        let borrowed = TranscriptPresentation(subtitles: previous, usesTrackSpeakerRoles: false)
        XCTAssertEqual(borrowed.row(at: 1)?.cue, old.row(at: 1)?.cue)
        XCTAssertEqual(borrowed.row(at: 1)?.lane, .unassigned)
        let single = TranscriptPresentation(subtitles: packet([line(1, 2, 3, "One")]), usesTrackSpeakerRoles: true)
        XCTAssertEqual(single.row(at: 0)?.lane, .unassigned)
        let local = TranscriptPresentation(subtitles: packet([line(1, 2, nil, "No speaker model")]), usesTrackSpeakerRoles: true)
        XCTAssertEqual(local.row(at: 0)?.lane, .unassigned)
    }

    func testExistingSavedTranscriptSelectionDoesNotMixRowsFromOtherPacket() {
        let kept = packet([line(1, 1.6, nil, "Saved original")])
        let remote = packet([line(1, 1.6, 3, "Remote A"), line(2, 2.4, 0, "Remote B")])
        let local = SaveToPhone.merging(remote, into: kept, localTranscript: true)
        let saved = TranscriptPresentation(subtitles: local, usesTrackSpeakerRoles: true)
        XCTAssertEqual(saved.row(at: 0)?.cue.original, "Saved original")
        XCTAssertEqual(saved.row(at: 0)?.lane, .unassigned)
        XCTAssertNil(saved.row(at: 1))
    }
}
