#if os(macOS)
import CoreGraphics
import ImageIO
import XCTest
@testable import MoongateCore

final class SavedVideoSummaryTests: XCTestCase {
    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("moongate-saved-reader-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func jpeg() throws -> Data {
        let atlas = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        atlas.setFillColor(red: 0.25, green: 0.45, blue: 0.60, alpha: 1)
        atlas.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let bytes = NSMutableData()
        let dst = try XCTUnwrap(CGImageDestinationCreateWithData(bytes as CFMutableData, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dst, try XCTUnwrap(atlas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        return bytes as Data
    }

    private func note(_ track: URL, _ doc: SubtitleDocument) throws -> VideoSummary {
        let diagram = VideoSummary.Diagram(nodes: ["Observation", "Choice"], edges: [.init(from: 1, to: 2, label: "supports")])
        let chapter = VideoSummary.Chapter(title: "Example", lead: "An anchored point", frameCue: 1,
            paragraphs: [.init(kind: .example, text: "Evidence at the first cue.", cue: 1)], diagram: diagram)
        let summary = try VideoSummary(sourceDigest: VideoSummary.digest(doc), overview: "Saved text",
            diagram: diagram, sections: [.init(first: 1, last: 1, disposition: .chapter, chapter: chapter)])
        try IllustratedSummary(summary: summary, frames: [jpeg()]).save(beside: track, document: doc)
        return summary
    }

    private func edition(_ root: URL, language: String, time: TimeInterval) throws
      -> (track: URL, document: SubtitleDocument, artifacts: [LibraryArtifact]) {
        let srt = root.appendingPathComponent("Talk.en.\(language).srt")
        try Data("1\n00:00:02,000 --> 00:00:03,000\nExample\n".utf8).write(to: srt)
        let track = SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt)
        let doc = SubtitleDocument(targetLanguage: language, style: .bilingual,
                                   cues: [.init(start: 2, end: 3, original: "Example", translation: "Example \(language)")])
        try doc.encodedData().write(to: track)
        let date = Date(timeIntervalSince1970: time)
        for file in [srt, track] {
            try FileManager.default.setAttributes([.modificationDate: date, .posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        return (track, doc, [
            try LibraryArtifact(role: .translatedSubtitle, relativePath: srt.lastPathComponent, size: nil),
            try LibraryArtifact(role: .subtitleDocument, relativePath: track.lastPathComponent, size: nil)
        ])
    }

    private func version(_ artifacts: [LibraryArtifact], language: String = "zh-Hans") -> LibraryVersion {
        LibraryVersion(number: 1, processing: .init(state: .completed, stage: .complete, progress: 1,
            configuration: .init(targetLanguage: language)), artifacts: artifacts)
    }

    func testOpensRegisteredCurrentTextAndChecksTheSameSavedInode() throws {
        try withRoot { root in
            let e = try edition(root, language: "zh-Hans", time: 1_700_000_000)
            let v = version(e.artifacts)
            let summary = try note(e.track, e.document)
            let opened = try XCTUnwrap(SavedVideoSummary.open(v, root: root))
            XCTAssertEqual(opened.summary, summary)
            XCTAssertEqual(opened.document, e.document)
            XCTAssertTrue(opened.isCurrent())
            let saved = IllustratedSummary.url(beside: e.track)
            let contents = try Data(contentsOf: saved)
            try FileManager.default.moveItem(at: saved, to: root.appendingPathComponent("retired"))
            try contents.write(to: saved)
            XCTAssertFalse(opened.isCurrent())
        }
    }

    func testNeverLoadsDifferentSavedEditionOrRawOnlyFallback() throws {
        try withRoot { root in
            let older = try edition(root, language: "fr", time: 1_700_000_100)
            let preferred = try edition(root, language: "zh-Hans", time: 1_700_000_000)
            let v = version(older.artifacts + preferred.artifacts)
            _ = try note(older.track, older.document)
            XCTAssertNil(SavedVideoSummary.open(v, root: root))
            let desired = try note(preferred.track, preferred.document)
            XCTAssertEqual(SavedVideoSummary.open(v, root: root)?.summary, desired)
            XCTAssertNil(SavedVideoSummary.open(version([preferred.artifacts[0]]), root: root))
            let plain = try XCTUnwrap(SubtitleDocument.fromSourceSubtitle(
                "1\n00:00:02,000 --> 00:00:03,000\nChanged\n", fileName: "change.srt"))
            try plain.encodedData().write(to: preferred.track, options: .atomic)
            XCTAssertNil(SavedVideoSummary.open(v, root: root))
        }
    }

    func testNamedSummarySymlinkAndUnsafePreferredTrackFailClosed() throws {
        try withRoot { root in
            let e = try edition(root, language: "zh-Hans", time: 1_700_000_000)
            let v = version(e.artifacts)
            _ = try note(e.track, e.document)
            let saved = IllustratedSummary.url(beside: e.track)
            let alternate = root.appendingPathComponent("foreign-summary")
            try FileManager.default.moveItem(at: saved, to: alternate)
            try FileManager.default.createSymbolicLink(at: saved, withDestinationURL: alternate)
            XCTAssertNil(SavedVideoSummary.open(v, root: root))
            XCTAssertTrue(FileManager.default.fileExists(atPath: alternate.path))
            try FileManager.default.removeItem(at: saved)
            try FileManager.default.moveItem(at: alternate, to: saved)
            try FileManager.default.setAttributes([.posixPermissions: 0o662], ofItemAtPath: e.track.path)
            XCTAssertNil(SavedVideoSummary.open(v, root: root))
        }
    }
}
#endif
