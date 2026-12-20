import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import MoongateCore

final class IllustratedSummaryMarkdownTests: XCTestCase {
    func testExportsCaptionAnchorsAndExistingImageWithSafeReadableProse() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-markdown-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let document = SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: [
            .init(start: 12.221, end: 12.890, original: "Question"),
            .init(start: 12.488, end: 14, original: "Reply")
        ])
        let graph = VideoSummary.Diagram(nodes: ["Question", "Reply"],
                                        edges: [.init(from: 1, to: 2, label: "answers", cue: 2)])
        let fence = String(repeating: "\u{60}", count: 3)
        let prose = """
        First line
        Second line
        \(fence)swift
        if enabled {
            print("keep this indentation")
        }
        \(fence)
        $x_1 + y_2$ and ![unsafe](https://example.invalid/pixel)
        \(fence)swift
        ![not an image](file:///outside)
        """
        let chapter = VideoSummary.Chapter(title: "Example", lead: "A grounded note", frameCue: 2,
                                          paragraphs: [.init(kind: .example, text: prose, cue: 2)], diagram: graph)
        let summary = try VideoSummary(sourceDigest: VideoSummary.digest(document), overview: "Read the source",
            diagram: graph, sections: [.init(first: 1, last: 2, disposition: .chapter, chapter: chapter)])
        let picture = try tinyJPEG()
        let book = IllustratedSummary(summary: summary, frames: [picture])
        let report = directory.appendingPathComponent("Export")
        try book.export(to: report, title: "Report", sourceNote: "Known source", document: document,
                        subtitleCueLabel: "Caption") { _ in "Example" }
        let markdown = try String(contentsOf: report.appendingPathComponent("summary.md"), encoding: .utf8)
        XCTAssertTrue(markdown.contains("Caption #1 · 00:00:12.221"))
        XCTAssertTrue(markdown.contains("![Caption #2 · 00:00:12.488](images/frame-1.jpg)"))
        XCTAssertTrue(markdown.contains("Question → answers → Reply (Caption #2 · 00:00:12.488)"))
        XCTAssertTrue(markdown.contains("First line  \nSecond line"))
        XCTAssertTrue(markdown.contains("\(fence)swift\nif enabled {\n    print(\"keep this indentation\")"))
        XCTAssertTrue(markdown.contains("https&#58;//example"))
        XCTAssertTrue(markdown.contains("\\$x\\_1"))
        XCTAssertFalse(markdown.contains("![unsafe]"))
        XCTAssertFalse(markdown.contains("![not an image]"))
        XCTAssertFalse(markdown.contains(directory.path))
        XCTAssertEqual(try Data(contentsOf: report.appendingPathComponent("images/frame-1.jpg")), picture)

        let stale = SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: [
            .init(start: 12.221, end: 12.890, original: "Different text"),
            .init(start: 12.488, end: 14, original: "Reply")
        ])
        let held = directory.appendingPathComponent("MustNotWrite")
        XCTAssertThrowsError(try book.export(to: held, title: "Report", sourceNote: "", document: stale) { _ in "" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path))
    }

    private func tinyJPEG() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.15, green: 0.35, blue: 0.60, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes as CFMutableData, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }
}
