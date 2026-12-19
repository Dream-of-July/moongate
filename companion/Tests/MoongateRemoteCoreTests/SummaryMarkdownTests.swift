import Foundation
import XCTest
@testable import MoongateRemoteCore

final class SummaryMarkdownTests: XCTestCase {
    private let image = Data([0xFF, 0xD8, 0x42, 0xFF, 0xD9])

    func testArchiveIsDeterministicAndUsesStandardZIPMarkers() throws {
        let (track, summary) = try sample()
        let rendered = try SummaryMarkdown(title: "../no external file", summary: summary, selectedTrack: track)
        let zip = try rendered.zipBytes()
        XCTAssertEqual(zip.prefix(4), Data([0x50, 0x4B, 0x03, 0x04]))
        XCTAssertEqual(zip.suffix(22).prefix(4), Data([0x50, 0x4B, 0x05, 0x06]))
        XCTAssertEqual(zip, try rendered.zipBytes())
    }

    private func sample() throws -> (RemoteSubtitles, RemoteSummary) {
        let track = RemoteSubtitles(originalLanguage: "zh", targetLanguage: nil, cues: [
            .init(start: 12.221, end: 12.488, original: "问题"),
            .init(start: 12.221, end: 12.900, original: "回答"),
        ])
        let first = try XCTUnwrap(RemoteSummary.CueReference(index: 0, cues: track.cues))
        let next = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: track.cues))
        let related = RemoteSummary.Relation(from: "问题", label: "[细节]", to: "回答", evidence: next)
        let summary = try RemoteSummary(cueCount: 2,
            overview: "第一行\n第二行 <tag> ![bad](https://example.invalid/hidden) $x^2$",
            relations: [related], chapters: [
                .init(title: "第一章", lead: "讲者的示例", seconds: first.start, jpeg: image, frameSeconds: 42.411,
                      paragraphs: [.init(kind: "code", text: "  let x = 1\n" + String(repeating: "\u{60}", count: 3), seconds: next.start, evidence: next)],
                      relations: [], evidence: first, pictureCue: next),
                .init(title: "纯音频", lead: "", seconds: 90, jpeg: Data(), frameSeconds: 90, paragraphs: [], relations: [],
                      evidence: next, pictureCue: next),
            ], sourceRevision: track.summaryRevision())
        return (track, summary)
    }

    func testVerifiedSelectedTrackKeepsProseGraphCodeAndActualJPEGBytes() throws {
        let (track, summary) = try sample()
        let result = try SummaryMarkdown(title: "中英示例\nFrom Notes", summary: summary, selectedTrack: track)
        XCTAssertTrue(result.markdown.contains("# 中英示例 From Notes"))
        XCTAssertTrue(result.markdown.contains("第一行  \n第二行 &lt;tag&gt;"))
        XCTAssertTrue(result.markdown.contains(#"\!\[bad\]\(https&#58;//example\.invalid/hidden\) \$x^2\$"#))
        XCTAssertTrue(result.markdown.contains("字幕 1 · 00:00:12.221–00:00:12.488"))
        XCTAssertTrue(result.markdown.contains("字幕 2 · 00:00:12.221–00:00:12.900"))
        XCTAssertTrue(result.markdown.contains("### 关系图"))
        XCTAssertTrue(result.markdown.contains("截图参考：字幕 2"))
        XCTAssertTrue(result.markdown.contains("（不是取帧时间）"))
        XCTAssertFalse(result.markdown.contains("00:00:42.411"))
        XCTAssertEqual(result.frames, [1: image])
        XCTAssertTrue(result.markdown.contains("(images/frame-1.jpg)"))
        XCTAssertFalse(result.markdown.contains("frame-2.jpg"))
        let delimiter = String(repeating: "\u{60}", count: 4)
        XCTAssertTrue(result.markdown.contains(delimiter + "\n  let x = 1\n" + String(repeating: "\u{60}", count: 3) + "\n" + delimiter))
    }

    func testSameTimesDifferentContentIsNotTheSelectedEdition() throws {
        let (track, summary) = try sample()
        var changed = track
        changed.cues[1].original = "另一句，时间不变"
        XCTAssertThrowsError(try SummaryMarkdown(title: "样本", summary: summary, selectedTrack: changed)) {
            XCTAssertEqual($0 as? SummaryMarkdown.Failure, .editionChanged)
        }
    }

    func testUnverifiedAndLegacyEditionsKeepPhotosWithoutInventingPositions() throws {
        let (track, summary) = try sample()
        let legacy = RemoteSummary(cueCount: summary.cueCount, overview: summary.overview,
                                   relations: summary.relations, chapters: summary.chapters)
        for result in [try SummaryMarkdown(title: "样本", summary: legacy, selectedTrack: track),
                       try SummaryMarkdown(title: "样本", summary: summary, selectedTrack: nil)] {
            XCTAssertTrue(result.markdown.contains("未核对字幕版本"))
            XCTAssertTrue(result.markdown.contains("存档截图，取帧时间未核实。"))
            XCTAssertFalse(result.markdown.contains("00:00:"))
            XCTAssertEqual(result.frames, [1: image])
        }
    }

    func testReferenceWithWrongReportedStartIsNotPresentedAsChapterTime() throws {
        let (track, summary) = try sample()
        let result = try SummaryMarkdown(title: "样本", summary: summary, selectedTrack: track)
        let noImageChapter = try XCTUnwrap(result.markdown.components(separatedBy: "## 纯音频").last)
        XCTAssertEqual(noImageChapter.trimmingCharacters(in: .whitespacesAndNewlines), "")
    }
}
