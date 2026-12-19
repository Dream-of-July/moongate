import Foundation
import XCTest
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost

final class SubtitleEvidenceProjectionTests: XCTestCase {
    func testTypedCitationsKeepTheExistingIllustrationAndSeparateItsTime() throws {
        let document = SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: [
            .init(start: 12.221, end: 12.890, original: "Question", translation: nil),
            .init(start: 12.221, end: 14, original: "Reply", translation: nil)
        ])
        let graph = VideoSummary.Diagram(nodes: ["Question", "Reply"],
                                        edges: [.init(from: 1, to: 2, label: "answered by", cue: 2)])
        let local = try VideoSummary(sourceDigest: VideoSummary.digest(document), overview: "Example", diagram: graph,
            sections: [.init(first: 1, last: 2, disposition: .chapter,
                chapter: .init(title: "Example", lead: "Reply", frameCue: 2,
                               paragraphs: [.init(kind: .example, text: "Reply", cue: 2)], diagram: graph))])
        let projectedBytes = Data([1, 2, 3]) // inert stand-in for the already-validated legacy book image
        let dto = try AppLibrarySource.summaryProjection(local, frames: [projectedBytes], document: document)
        XCTAssertEqual(dto.chapters[0].jpeg, projectedBytes)
        XCTAssertEqual(dto.chapters[0].frameSeconds, 12.221) // legacy Mac frame hint unchanged
        XCTAssertEqual(dto.chapters[0].pictureCue?.index, 1)
        var track = RemoteSubtitles(originalLanguage: nil, targetLanguage: nil, cues: [])
        track.cues = document.cues.map { .init(start: $0.start, end: $0.end, original: $0.shownOriginal) }
        XCTAssertEqual(dto.evidence(in: track)?.verified(dto.chapters[0].paragraphs[0].evidence)?.index, 1)
        XCTAssertEqual(dto.evidence(in: track)?.verified(dto.relations[0].evidence)?.end, 14.0)
        track.cues[1].original = "Different words at the same time"
        XCTAssertNil(dto.evidence(in: track))
        XCTAssertEqual(dto.chapters[0].jpeg, projectedBytes)
    }
}
