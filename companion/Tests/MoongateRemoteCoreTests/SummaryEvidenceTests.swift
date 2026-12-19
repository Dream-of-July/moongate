import Foundation
import XCTest
@testable import MoongateRemoteCore

final class SummaryEvidenceTests: XCTestCase {
    private var cues: [RemoteCue] { [
        .init(start: 12.221, end: 12.890, original: "Question"),
        .init(start: 12.221, end: 14.000, original: "Reply"),
    ] }

    private func track(_ cues: [RemoteCue]) -> RemoteSubtitles {
        var result = RemoteSubtitles(originalLanguage: nil, targetLanguage: nil, cues: [])
        result.cues = cues
        return result
    }

    func testExactOrdinalAndFractionalClocksArePinnedToOneEdition() throws {
        let actual = track(cues)
        let first = try XCTUnwrap(RemoteSummary.CueReference(index: 0, cues: actual.cues))
        let reply = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: actual.cues))
        let edge = RemoteSummary.Relation(from: "Question", label: "answered by", to: "Reply", evidence: reply)
        let paragraph = RemoteSummary.Paragraph(kind: "example", text: "Reply", seconds: reply.start, evidence: reply)
        let note = try RemoteSummary(cueCount: 2, overview: "Example", relations: [edge], chapters: [
            .init(title: "Example", lead: "Reply", seconds: first.start, jpeg: Data([1, 2]),
                  frameSeconds: reply.start, paragraphs: [paragraph], relations: [edge], evidence: first, pictureCue: reply)
        ], sourceRevision: actual.summaryRevision())
        let restored = try JSONDecoder().decode(RemoteSummary.self, from: JSONEncoder().encode(note))
        XCTAssertEqual(restored, note)
        let checked = try XCTUnwrap(restored.evidence(in: actual))
        XCTAssertEqual(checked.verified(restored.relations[0].evidence)?.index, 1)
        XCTAssertEqual(checked.verified(paragraph.evidence, reportedStart: 12.221)?.end, 14.000)
        XCTAssertNil(checked.verified(paragraph.evidence, reportedStart: 12.222))
        XCTAssertNotEqual(checked.verified(first), checked.verified(reply))
        var swapped = actual.cues
        swapped[1].original = "A different reply at exactly the same time"
        XCTAssertNil(restored.evidence(in: track(swapped)))
        XCTAssertNil(restored.evidence(in: track(Array(actual.cues.reversed()))))
        let forwarded = restored.textOnly
        XCTAssertTrue(forwarded.chapters[0].jpeg.isEmpty)
        XCTAssertEqual(forwarded.chapters[0].pictureCue, reply)
        XCTAssertEqual(forwarded.chapters[0].paragraphs[0].evidence, reply)
        XCTAssertEqual(forwarded.relations[0].evidence, reply)
        XCTAssertNotNil(forwarded.evidence(in: actual))
    }

    func testLegacySummaryCanDecodeButHasNoCitationAuthority() throws {
        let old = Data(#"{"cueCount":1,"overview":"Old","relations":[],"chapters":[{"title":"Old","lead":"Text","seconds":1,"jpeg":"","frameSeconds":1,"paragraphs":[{"kind":"example","text":"Text","seconds":1}],"relations":[]}]}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteSummary.self, from: old)
        XCTAssertEqual(decoded.overview, "Old")
        XCTAssertEqual(decoded.chapters[0].paragraphs[0].text, "Text")
        XCTAssertNil(decoded.chapters[0].evidence)
        XCTAssertNil(decoded.evidence(in: track([.init(start: 1, end: 2, original: "Text")])))
        XCTAssertEqual(try JSONDecoder().decode(RemoteSummary.self, from: JSONEncoder().encode(decoded)), decoded)
    }

    func testPictureReferenceIsAProvenSubtitleHintNotTheArchivedClock() throws {
        let active = track(cues)
        let cue = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: active.cues))
        let note = try RemoteSummary(cueCount: 2, overview: "Notes", relations: [], chapters: [
            .init(title: "Photo", lead: "Legacy note", seconds: 12.221, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                  frameSeconds: 42.411, paragraphs: [], relations: [], pictureCue: cue),
        ], sourceRevision: active.summaryRevision())
        let chapter = try XCTUnwrap(note.chapters.first)
        XCTAssertEqual(chapter.pictureReference(in: note.evidence(in: active)), .subtitleHint(cue))
        XCTAssertNotEqual(chapter.frameSeconds, cue.start)

        var changed = active
        changed.cues[1].original = "Same clocks, different recording text"
        XCTAssertEqual(chapter.pictureReference(in: note.evidence(in: changed)), .archive)
        XCTAssertEqual(chapter.pictureReference(in: nil), .archive)
        let textOnly = try XCTUnwrap(note.textOnly.chapters.first)
        XCTAssertNil(textOnly.pictureReference(in: note.evidence(in: active)),
                     "A requested cue without a picture grants no image action")
        XCTAssertEqual(chapter.lead, "Legacy note")
    }

    func testCaptionActionIsExactForSameMountedRouteAndReplacedGenerationCannotBorrowIt() throws {
        let active = track(cues)
        let owner = NSObject(), otherOwner = NSObject(), native = NSObject(), replacement = NSObject()
        let edition = UUID()
        func identity(_ controller: NSObject, _ item: NSObject, _ revision: UUID? = nil) -> SummaryCaptionPlaybackIdentity {
            .init(controller: ObjectIdentifier(controller), playerItem: ObjectIdentifier(item), edition: revision ?? edition)
        }
        let sealed = identity(owner, native)
        let cue = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: active.cues))
        XCTAssertEqual(sealed.destination(for: cue, current: sealed, track: active, lastSeekableTime: 100), 12.221)
        XCTAssertNil(sealed.destination(for: cue, current: nil, track: active, lastSeekableTime: 100))
        XCTAssertNil(sealed.destination(for: cue, current: identity(owner, replacement), track: active, lastSeekableTime: 100))
        XCTAssertNil(sealed.destination(for: cue, current: identity(otherOwner, native), track: active, lastSeekableTime: 100))
        XCTAssertNil(sealed.destination(for: cue, current: identity(owner, native, UUID()), track: active, lastSeekableTime: 100))
        XCTAssertNil(sealed.destination(for: cue, current: sealed, track: active, lastSeekableTime: 12.220))
        XCTAssertNil(sealed.destination(for: cue, current: sealed, track: active, lastSeekableTime: .infinity))
        var changed = active
        changed.cues[1].end = 14.001
        XCTAssertNil(sealed.destination(for: cue, current: sealed, track: changed, lastSeekableTime: 100))
        let zero = track([.init(start: 1, end: 1, original: "Not a time span")])
        let zeroCue = try XCTUnwrap(RemoteSummary.CueReference(index: 0, cues: zero.cues))
        XCTAssertNil(sealed.destination(for: zeroCue, current: sealed, track: zero, lastSeekableTime: 100))
    }

    func testStockReaderDoesNotConvertSavedImageOrOCRClocksIntoPlaybackActions() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ios = root.appendingPathComponent("iOS/MoongateCompanion")
        let reader = try String(contentsOf: ios.appendingPathComponent("Views/PhoneSummaryPage.swift"), encoding: .utf8)
        let player = try String(contentsOf: ios.appendingPathComponent("Player/PlayerScreen.swift"), encoding: .utf8)
        let controls = try String(contentsOf: ios.appendingPathComponent("Player/PlayerControls.swift"), encoding: .utf8)
        let stockChapter = try XCTUnwrap(reader.range(of: "private func chapter(_ chapter: RemoteSummary.Chapter,"))
        let body = reader[stockChapter.upperBound...]
        XCTAssertFalse(body.contains("chapter.frameSeconds"))
        XCTAssertTrue(body.contains("chapter.pictureReference(in: evidence)"))
        XCTAssertTrue(body.contains("jump(chapter.seconds)"))
        XCTAssertTrue(body.contains(#"if paragraph.kind != "画面" { jump(paragraph.seconds) }"#))
        XCTAssertTrue(reader.contains("guard summary.evidence(in: currentExportTrack())?.verified(ref) == ref else { return }"))
        XCTAssertTrue(player.contains("Self.readyLocalItem(controller) === item"))
        XCTAssertTrue(player.contains("summaryOwnerMounted, case let .summary(_, activeRoute)? = reading.page"))
        XCTAssertTrue(player.contains("activeRoute === route"))
        XCTAssertTrue(controls.contains("reading.showSummary(on: controller)"))
    }

    func testWellShapedButWrongCueClockCannotBeClaimed() throws {
        let actual = track(cues)
        let note = try RemoteSummary(cueCount: 2, overview: "Example", relations: [], chapters: [],
                                     sourceRevision: actual.summaryRevision())
        let forged = try JSONDecoder().decode(RemoteSummary.CueReference.self,
            from: Data(#"{"index":1,"start":12.221,"end":12.890}"#.utf8))
        XCTAssertNil(note.evidence(in: actual)?.verified(forged))
        XCTAssertNil(RemoteSummary.CueReference(index: -1, cues: cues))
    }
}
