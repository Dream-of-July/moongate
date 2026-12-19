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
