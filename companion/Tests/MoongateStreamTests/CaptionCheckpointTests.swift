import Foundation
import XCTest
@testable import MoongateStream

final class CaptionCheckpointTests: XCTestCase {
    func testResumeNeedsTheSameLinkSourceTimelineLanguageModelAndService() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let entry = StreamEntry(id: "stream:one", url: URL(string: "https://example.org/watch")!,
                                title: "Test", added: Date(), translation: .deepSeek)
        let rows = [LiveCue(start: 0, end: 2, original: "Start"), LiveCue(start: 2, end: 4, original: "End")]
        var endpoint = try XCTUnwrap(entry.translation.preset)
        func key(_ lines: [LiveCue], _ language: String = "en") throws -> String {
            try XCTUnwrap(CaptionCheckpoint.key(entry: entry, language: language, rows: lines, endpoint: endpoint))
        }
        let first = try key(rows)
        XCTAssertNil(CaptionCheckpoint.key(entry: entry, language: "en", rows: rows, endpoint: nil))
        var changed = rows
        changed[1].end += 0.5
        XCTAssertNotEqual(first, try key(changed))
        changed[1] = LiveCue(start: 2, end: 4, original: "Changed")
        XCTAssertNotEqual(first, try key(changed))
        XCTAssertNotEqual(first, try key(rows, "ja"))
        endpoint.model = "another"
        XCTAssertNotEqual(first, try key(rows))
        endpoint.address = "https://example.org"
        let other = try key(rows)
        let original = CaptionCheckpoint(directory: folder, id: entry.id)
        await original.save(["开头"], key: first)
        let replay = CaptionCheckpoint(directory: folder, id: entry.id)
        let wrong = await replay.resume(key: other, count: 2)
        XCTAssertTrue(wrong.isEmpty)
        let partial = await replay.resume(key: first, count: 2)
        XCTAssertEqual(partial, ["开头"])
        await replay.save(["开头", "结尾"], key: first)
        await original.save(["旧批次"], key: first)
        let completed = await replay.resume(key: first, count: 2)
        XCTAssertEqual(completed, ["开头", "结尾"])
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let stored = try String(contentsOf: file, encoding: .utf8)
        for value in ["example.org", "Start", entry.id, "deepseek"] { XCTAssertFalse(stored.contains(value)) }
        await replay.discard()
        await replay.save(["已移除"], key: first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
