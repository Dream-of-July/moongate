import XCTest
import MoongateRemoteCore
@testable import MoongateRemoteDevHost

final class FolderNamingTests: XCTestCase {
    func testVideoRoles() {
        XCTAssertEqual(FolderNaming.video("T [1LRvMRC_pfY].mp4"), .init(base: "T [1LRvMRC_pfY]", role: .original))
        XCTAssertEqual(FolderNaming.video("T [1LRvMRC_pfY]（字幕版）.mp4"), .init(base: "T [1LRvMRC_pfY]", role: .burned))
        XCTAssertEqual(FolderNaming.video("T [1LRvMRC_pfY]（字幕版）-HD 720p.mov"), .init(base: "T [1LRvMRC_pfY]", role: .burned))
        XCTAssertEqual(FolderNaming.video("T [x] (subtitled) 2.mp4")?.role, .burned)
        XCTAssertNil(FolderNaming.video("T [x].en.srt"))
        XCTAssertEqual(FolderNaming.video("T.MKV")?.role, .original)
    }

    func testSidecars() {
        let base = "T [ZS1VWzarDHg]"
        let doc = FolderNaming.sidecar("\(base).local-asr.ja.zh-Hans.subtitles.json", base: base)
        XCTAssertEqual(doc?.kind, .subtitleDocument)
        XCTAssertEqual(doc?.originalLanguage, "ja")
        XCTAssertEqual(doc?.targetLanguage, "zh-Hans")
        let srt = FolderNaming.sidecar("\(base).local-asr.ja.srt", base: base)
        XCTAssertEqual(srt?.kind, .srt)
        XCTAssertEqual(srt?.originalLanguage, "ja")
        XCTAssertNil(srt?.targetLanguage)
        XCTAssertEqual(FolderNaming.sidecar("\(base).en.zh-Hans.srt", base: base)?.targetLanguage, "zh-Hans")
        XCTAssertEqual(FolderNaming.sidecar("\(base).local-asr.ja.zh-Hans.screen.json", base: base)?.kind, .screenText)
        XCTAssertNil(FolderNaming.sidecar("\(base).mp4", base: base))
        XCTAssertNil(FolderNaming.sidecar("Other.en.srt", base: base))
        // A longer title that starts with the same words is not a sidecar.
        XCTAssertNil(FolderNaming.sidecar("\(base) extra cut.en.srt", base: base))
    }

    func testTitleAndSite() {
        XCTAssertEqual(FolderNaming.titleAndSite("The Biggest Launch [1LRvMRC_pfY]").title, "The Biggest Launch")
        XCTAssertEqual(FolderNaming.titleAndSite("The Biggest Launch [1LRvMRC_pfY]").site, "YouTube")
        XCTAssertEqual(FolderNaming.titleAndSite("视频 [BV1xx411c7mD]").site, "Bilibili")
        XCTAssertEqual(FolderNaming.titleAndSite("No id").title, "No id")
    }

    func testSRT() {
        let cues = SRT.parse("1\n00:00:01,000 --> 00:00:02,500\nHello\nworld\n\n2\n00:01:00,000 --> 00:01:01,000\nBye\n")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].start, 1)
        XCTAssertEqual(cues[0].end, 2.5)
        XCTAssertEqual(cues[0].text, "Hello\nworld")
        XCTAssertEqual(cues[1].start, 60)
    }

    func testFolderScanServesOnlyKnownIDs() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("not a real video".utf8).write(to: dir.appendingPathComponent("Clip [abcdefghijk].mp4"))
        try Data("1\n00:00:01,000 --> 00:00:02,000\nHi\n".utf8).write(to: dir.appendingPathComponent("Clip [abcdefghijk].en.srt"))
        let source = FolderSource(root: dir, hostName: "Mac", cacheDir: dir.appendingPathComponent("cache"))
        let snap = await source.rescan()
        XCTAssertEqual(snap.items.count, 1)
        let item = try XCTUnwrap(snap.items.first)
        XCTAssertEqual(item.title, "Clip")
        XCTAssertEqual(item.site, "YouTube")
        XCTAssertEqual(item.subtitleTracks, [RemoteSubtitleTrack(originalLanguage: "en", targetLanguage: nil)])
        let file = try await source.file(id: item.files[0].id)
        XCTAssertEqual(file.url.lastPathComponent, "Clip [abcdefghijk].mp4")
        do {
            _ = try await source.file(id: dir.appendingPathComponent("Clip [abcdefghijk].en.srt").path)
            XCTFail("a path must not work as an id")
        } catch {}
        let subs = try await source.subtitles(itemID: item.id)
        XCTAssertEqual(subs.cues.map(\.original), ["Hi"])
    }
}
