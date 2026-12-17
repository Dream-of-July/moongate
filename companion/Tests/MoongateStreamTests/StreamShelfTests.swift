import XCTest
@testable import MoongateStream

final class StreamShelfTests: XCTestCase {
    private let mp4 = "https://media.example/test.mp4"

    func testPermanentLinksDoNotLoseRequiredParameters() {
        XCTAssertEqual(StreamLink.permanent("https://www.youtube.com/watch?v=M7lc1UVf-VE&list=foo")?.absoluteString,
                       "https://youtu.be/M7lc1UVf-VE")
        XCTAssertEqual(StreamLink.permanent("https://youtube.com/shorts/M7lc1UVf-VE")?.absoluteString,
                       "https://youtu.be/M7lc1UVf-VE")
        XCTAssertNil(StreamLink.permanent("https://youtube.com.example.org/watch?v=M7lc1UVf-VE"))
        XCTAssertNil(StreamLink.permanent("https://example.org/path?token=test"))
        XCTAssertEqual(StreamLink.permanent(mp4)?.absoluteString, mp4)
    }

    @MainActor func testAddReopenAndRemove() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let shelf = StreamShelf(directory: folder)
        try shelf.add([mp4], titles: [mp4: "Test"])
        let item = try XCTUnwrap(shelf.entries.first)
        XCTAssertEqual(item.title, "Test")
        XCTAssertEqual(item.translation, .local)
        try shelf.add([mp4])
        XCTAssertEqual(shelf.entries.first?.added, item.added, "Re-adding the same link keeps its translation and summary identity")
        try shelf.add([mp4], translation: .original)
        let reopened = StreamShelf(directory: folder)
        XCTAssertEqual(reopened.entries.map(\.id), [item.id])
        XCTAssertEqual(reopened.entries.first?.translation, .original)
        XCTAssertThrowsError(try reopened.add(["https://media.example/two.mov", "file:///tmp"]))
        XCTAssertEqual(reopened.entries, shelf.entries)
        try reopened.remove(item.id)
        XCTAssertTrue(StreamShelf(directory: folder).entries.isEmpty)
    }

    @MainActor func testRemovingLinkRevokesOnlyItsSessionsAfterSaving() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let shelf = StreamShelf(directory: folder)
        try shelf.add([mp4, "https://media.example/second.mp4"], translation: .deepSeek)
        let item = try XCTUnwrap(shelf.entries.first)
        let first = shelf.playback(item)
        let second = shelf.playback(try XCTUnwrap(shelf.entries.last))
        let pending = shelf.playback(item)
        let approved = first.sourceID
        first.allowCloud()
        second.allowCloud()
        XCTAssertTrue(pending.beginCloudOffer())
        try shelf.rename(item.id, title: "Renamed while playing")
        try shelf.remove(item.id)
        XCTAssertFalse(first.cloudEnabled)
        XCTAssertNotEqual(first.sourceID, approved)
        pending.allowCloud()
        XCTAssertFalse(pending.cloudEnabled)
        XCTAssertTrue(second.cloudEnabled)
        try shelf.add([mp4], translation: .deepSeek)
        XCTAssertNotEqual(shelf.entries.first?.id, item.id)
        first.allowCloud()
        XCTAssertFalse(first.cloudEnabled)
        second.stop()
    }

    @MainActor func testFailedShelfRemovalLeavesPlaybackAndApprovalIntact() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let shelf = StreamShelf(directory: folder)
        try shelf.add([mp4], translation: .deepSeek)
        let item = try XCTUnwrap(shelf.entries.first)
        let session = shelf.playback(item)
        let source = session.sourceID
        session.allowCloud()
        // Make the test shelf unwritable without relying on permissions.
        let online = folder.appending(path: "Moongate/Online")
        try FileManager.default.moveItem(at: online, to: folder.appending(path: "backup"))
        try Data().write(to: online)
        XCTAssertThrowsError(try shelf.remove(item.id))
        XCTAssertEqual(shelf.entries, [item])
        XCTAssertEqual(session.sourceID, source)
        XCTAssertTrue(session.cloudEnabled)
        session.stop()
    }

    @MainActor func testLiveCuesExpireAndBackwardSeeksDiscardFutureLines() async throws {
        let entry = StreamEntry(id: "stream:test", url: try XCTUnwrap(URL(string: mp4)), title: "", added: Date(), translation: .original)
        let stream = StreamSession(entry)
        stream.receive("A", at: 0)
        stream.receive("B", at: 2)
        stream.receive("", at: 3)
        XCTAssertEqual(stream.cues.map(\.end), [2, 3])
        stream.receive("partial", at: 1)
        stream.receive("full", at: 1.2, replacingPartial: true)
        XCTAssertEqual(stream.cues.map(\.original), ["A", "full"])
        for time in 3...222 { stream.receive("next", at: Double(time)) }
        XCTAssertEqual(stream.cues.count, 200)
        stream.stop()
        stream.receive("late", at: 223)
        XCTAssertEqual(stream.cues.last?.original, "next")
    }

    @MainActor func testOriginalOnlyAndStaleApprovalsCannotEnableCloud() throws {
        let url = try XCTUnwrap(URL(string: mp4))
        func session(_ service: StreamTranslation) -> StreamSession {
            StreamSession(StreamEntry(id: "stream:test", url: url, title: "", added: Date(), translation: service))
        }
        let offline = session(.original)
        XCTAssertFalse(offline.beginCloudOffer())
        offline.allowCloud()
        XCTAssertFalse(offline.cloudEnabled)

        let cloud = session(.deepSeek)
        let source = cloud.sourceID
        XCTAssertTrue(cloud.beginCloudOffer())
        cloud.allowCloud(for: UUID(), endpoint: StreamTranslation.deepSeek.preset)
        XCTAssertFalse(cloud.cloudEnabled)
        cloud.allowCloud(for: source, endpoint: try XCTUnwrap(StreamTranslation.openAI.preset))
        XCTAssertFalse(cloud.cloudEnabled)
        cloud.allowCloud(for: source, endpoint: StreamTranslation.deepSeek.preset)
        XCTAssertTrue(cloud.cloudEnabled)
        XCTAssertFalse(cloud.beginCloudOffer())
        cloud.stop()
        XCTAssertNotEqual(source, cloud.sourceID)
        cloud.allowCloud(for: source)
        XCTAssertFalse(cloud.canOfferCloud)
        XCTAssertFalse(cloud.cloudEnabled)
    }

    @MainActor func testShortVideoStillHasTimeForLiveCaptionsAfterDiscovery() {
        XCTAssertFalse(StreamSession.nearEndOfShortClip(time: 4.9, duration: 10))
        XCTAssertTrue(StreamSession.nearEndOfShortClip(time: 6, duration: 10))
        XCTAssertFalse(StreamSession.nearEndOfShortClip(time: 30, duration: 0))
        XCTAssertFalse(StreamSession.nearEndOfShortClip(time: 59, duration: 60))
    }

    func testWebNavigationStaysOnTheAddedVideo() throws {
        let source = try XCTUnwrap(URL(string: "https://youtu.be/M7lc1UVf-VE"))
        XCTAssertTrue(StreamLink.sameVideo(source, try XCTUnwrap(URL(string: "https://www.youtube.com/embed/M7lc1UVf-VE?mute=1"))))
        XCTAssertFalse(StreamLink.sameVideo(source, try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=A7lc1UVf-VE"))))
        let page = try XCTUnwrap(URL(string: "https://www.bilibili.com/video/BVabc123/"))
        XCTAssertTrue(StreamLink.isBilibiliVideo(page))
        XCTAssertFalse(StreamLink.sameVideo(page, page.appendingPathComponent("other")))
        XCTAssertFalse(StreamLink.isBilibiliVideo(try XCTUnwrap(URL(string: "https://www.bilibili.com.example.org/video/BVabc123/"))))
    }

    @MainActor func testPausedSeeksAndLateTranscriptsNeverStartRequests() async throws {
        let entry = StreamEntry(id: "stream:test", url: try XCTUnwrap(URL(string: mp4)), title: "", added: Date(), translation: .deepSeek)
        let stream = StreamSession(entry)
        stream.allowCloud()
        var calls = 0
        stream.translate = { line in calls += 1; return line }
        stream.receive("no player", at: 0)
        try await Task.sleep(for: .milliseconds(400))
        stream.nativePlaying = { true }
        stream.receive("interrupted", at: 1)
        stream.nativePlaying = { false }
        try await Task.sleep(for: .milliseconds(400))
        stream.receive("seek", at: 40)
        stream.receive("late", at: 41)
        stream.nativePlaying = { true }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(calls, 0)
        stream.stop()
    }

    @MainActor func testOnlyLatestCueGetsItsOwnTranslation() async throws {
        let entry = StreamEntry(id: "stream:test", url: try XCTUnwrap(URL(string: mp4)), title: "", added: Date(), translation: .deepSeek)
        let stream = StreamSession(entry)
        stream.nativePlaying = { true }
        let translated = expectation(description: "translation arrives")
        stream.allowCloud()
        stream.translate = { "译文 " + $0 }
        stream.changed = { [weak stream] in
            if stream?.cues.last?.translation != nil { translated.fulfill() }
        }
        stream.receive("first", at: 1)
        stream.receive("second", at: 2)
        await fulfillment(of: [translated], timeout: 3)
        XCTAssertEqual(stream.cues.map(\.translation), [nil, "译文 second"])
        stream.stop()
    }

    @MainActor func testSlowRequestsCompleteIndependentlyAndCloudRequiresConsent() async throws {
        let entry = StreamEntry(id: "stream:test", url: try XCTUnwrap(URL(string: mp4)), title: "", added: Date(), translation: .deepSeek)
        let stream = StreamSession(entry)
        stream.nativePlaying = { true }
        var calls: [String] = []
        stream.translate = { text in
            calls.append(text)
            try await Task.sleep(for: .milliseconds(1500))
            return text.uppercased()
        }
        stream.receive("private", at: 0)
        try await Task.sleep(for: .milliseconds(400))
        stream.allowCloud()
        stream.receive("one", at: 1)
        try await Task.sleep(for: .seconds(1))
        stream.receive("two", at: 2)
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while stream.cues.compactMap(\.translation).count < 2 && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(50))
        }
        stream.stopCloud()
        stream.receive("private", at: 3)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(calls, ["one", "two"])
        XCTAssertEqual(stream.cues.map(\.translation), [nil, "ONE", "TWO", nil])
        stream.stop()
    }
}
