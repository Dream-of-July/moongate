import AVFoundation
import Foundation
import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

@MainActor
final class SubtitleMatchTests: XCTestCase {
    private let query = "needle"

    func testVisibleVideosGetTheEarliestMatchingLineByItemID() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, _) = try await fixture.openLibrary()
        workspace.searchText = query
        try await waitUntil { workspace.subtitleSearchStatus == .complete }

        XCTAssertEqual(Set(workspace.projectedItems.map(\.id)), Set(fixture.items.map(\.id)))
        XCTAssertEqual(workspace.subtitleMatches.count, 2)
        let first = try XCTUnwrap(workspace.subtitleMatches[fixture.items[0].id])
        let second = try XCTUnwrap(workspace.subtitleMatches[fixture.items[1].id])
        XCTAssertEqual(first.itemID, fixture.items[0].id)
        XCTAssertEqual(second.itemID, fixture.items[1].id)
        XCTAssertEqual(first.text, "Needle in Café")
        XCTAssertEqual(first.startSeconds, 5.125)
        XCTAssertEqual(second.text, "A translated Needle")
        XCTAssertEqual(second.startSeconds, 73.5)
        XCTAssertEqual(first.versionID, fixture.items[0].latestVersion?.id)
        XCTAssertEqual(first.query, query)
        XCTAssertNil(workspace.subtitleMatches[fixture.items[2].id], "Title and tags alone do not supply a subtitle hit.")
        XCTAssertNil(workspace.subtitleMatches[fixture.items[3].id])
        XCTAssertEqual(second.formattedTime, "1:13")
        for (language, expected) in [
            (AppLanguage.en, "Play from 1:13. Subtitle: A translated Needle"),
            (.zhHans, "从 1:13 播放。字幕：A translated Needle"),
            (.zhHant, "從 1:13 播放。字幕：A translated Needle"),
        ] {
            XCTAssertEqual(second.accessibilityLabel(localizer: Localizer(language: language)), expected)
        }
        workspace.sidebarDestination = .pinned
        XCTAssertTrue(workspace.subtitleMatches.isEmpty)
    }

    func testChangedFileQueryLibraryAndRemovedItemRejectOldMatches() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, browse) = try await fixture.openLibrary()
        let itemID = fixture.items[0].id
        workspace.searchText = query
        try await waitUntil { workspace.subtitleMatches[itemID] != nil }
        let old = try XCTUnwrap(workspace.subtitleMatches[itemID])

        try fixture.write([.init(start: 12, end: 13, original: "New Needle")], path: "first.subtitles.json")
        browse.openSubtitleMatch(old)
        XCTAssertNil(browse.playerItemID)
        XCTAssertNil(workspace.playbackRequest)
        try await waitUntil { workspace.subtitleMatches[itemID]?.startSeconds == 12 }
        let updated = try XCTUnwrap(workspace.subtitleMatches[itemID])
        XCTAssertEqual(updated.versionID, old.versionID, "The in-place write kept the library version ID.")

        workspace.searchText = "translated"
        browse.openSubtitleMatch(updated)
        XCTAssertNil(workspace.playbackRequest)
        workspace.searchText = query
        try await waitUntil { workspace.subtitleMatches[itemID] != nil }
        let newQuery = try XCTUnwrap(workspace.subtitleMatches[itemID])
        XCTAssertNotEqual(updated, newQuery, "Returning to the same search term creates a new search.")
        browse.openSubtitleMatch(updated)
        XCTAssertNil(workspace.playbackRequest)

        browse.openSubtitleMatch(newQuery)
        let waiting = try XCTUnwrap(workspace.playbackRequest)
        let oldURL = workspace.fileStatus(for: itemID).videoURL
        let (otherWorkspace, otherBrowse) = try await fixture.openLibrary(named: "other", playerWindow: browse.playerWindow)
        otherWorkspace.searchText = query
        try await waitUntil { otherWorkspace.subtitleMatches[itemID] != nil }
        XCTAssertFalse(workspace.claimSubtitlePlaybackRequest(id: waiting.requestID, videoIdentity: oldURL.map(PlaybackFileIdentity.init)))
        XCTAssertNil(workspace.playbackRequest, "Changing libraries cancels an outstanding player request.")
        browse.openSubtitleMatch(newQuery)
        XCTAssertNil(workspace.playbackRequest, "The previous library can no longer open the shared player.")
        otherBrowse.openSubtitleMatch(newQuery)
        XCTAssertNil(otherWorkspace.playbackRequest, "Even identical item and edition IDs belong to another search.")

        _ = try await workspace.store.remove(itemID: itemID)
        try await workspace.reloadLibrary()
        browse.openSubtitleMatch(newQuery)
        XCTAssertNil(workspace.playbackRequest)
    }

    func testBrowseRequestSeeksOnceAndRevalidatesAtReadiness() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, browse) = try await fixture.openLibrary()
        workspace.searchText = query
        try await waitUntil { workspace.subtitleSearchStatus == .complete }
        let match = try XCTUnwrap(workspace.subtitleMatches[fixture.items[1].id])
        browse.openSubtitleMatch(match)
        let request = try XCTUnwrap(workspace.playbackRequest)
        XCTAssertEqual(browse.playerItemID, match.itemID)
        XCTAssertEqual(request.itemID, match.itemID)
        XCTAssertEqual(request.startSeconds, match.startSeconds)

        let url = try XCTUnwrap(workspace.fileStatus(for: match.itemID).videoURL)
        let identity = PlaybackFileIdentity(url)
        XCTAssertFalse(workspace.claimSubtitlePlaybackRequest(
            id: request.requestID, videoIdentity: PlaybackFileIdentity(fixture.root.appendingPathComponent("first.mp4"))
        ))
        XCTAssertEqual(workspace.playbackRequest, request, "The previous file must leave the request for the correct player.")
        let session = PlaybackSession(defaults: fixture.defaults)
        session.setVideo(url, hasBurnedSubtitles: false, identity: identity)
        var seeks: [Double] = []
        session.startSeeker = { _, seconds, done in
            seeks.append(seconds)
            done(true)
        }
        let view = PlayerSurfaceView(frame: .zero)
        view.player = session.player
        let coordinator = NativeVideoPlayer.Coordinator()
        coordinator.session = session
        let claim = { (id: UUID, identity: PlaybackFileIdentity?) in
            workspace.claimSubtitlePlaybackRequest(id: id, videoIdentity: identity)
        }
        coordinator.handle(request.requestID, startSeconds: request.startSeconds, claimSubtitleStart: claim,
                           in: view, onHandled: { _ in XCTFail("The workspace claims subtitle requests.") })
        XCTAssertTrue(seeks.isEmpty)
        session.itemBecameReady(duration: 120)
        coordinator.handle(request.requestID, startSeconds: request.startSeconds, claimSubtitleStart: claim,
                           in: view, onHandled: { _ in XCTFail("The workspace claims subtitle requests.") })
        let recreated = NativeVideoPlayer.Coordinator()
        recreated.session = session
        recreated.handle(request.requestID, startSeconds: request.startSeconds, claimSubtitleStart: claim,
                         in: view, onHandled: { _ in XCTFail("The workspace claims subtitle requests.") })
        XCTAssertEqual(seeks, [73.5])
        try await waitUntil { workspace.playbackRequest == nil }

        browse.openSubtitleMatch(match)
        let stale = try XCTUnwrap(workspace.playbackRequest)
        let waiting = PlaybackSession(defaults: fixture.defaults)
        waiting.setVideo(url, hasBurnedSubtitles: false, identity: identity)
        waiting.startSeeker = { _, seconds, _ in seeks.append(seconds) }
        waiting.startPlaybackAtSubtitleMatch(match.startSeconds) { claim(stale.requestID, identity) }
        workspace.searchText = "other search"
        waiting.itemBecameReady(duration: 120)
        XCTAssertEqual(seeks, [73.5])
        try await waitUntil { workspace.playbackRequest == nil }
    }

    func testCancelledLongFileScanStopsBeforeReturningTheLastLine() async {
        let cues = (0..<16_384).map { (index: Int) -> SubtitleDocument.Cue in
            let line: String = index == 16_383 ? "needle" : "line \(index)"
            return SubtitleDocument.Cue(start: Double(index), end: Double(index + 1), original: line)
        }
        let text = IndexedSubtitle(SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: cues))
        XCTAssertEqual(text.firstMatch(for: query)?.start, 16_383)
        let gate = DispatchSemaphore(value: 0)
        let needle = query
        let task = Task.detached {
            _ = gate.wait(timeout: .now() + 5)
            return text.firstMatch(for: needle)
        }
        task.cancel()
        gate.signal()
        let cancelled = await task.value
        XCTAssertNil(cancelled)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for the expected search or playback state.", file: file, line: line)
        throw DeadlineExceeded()
    }

    private struct DeadlineExceeded: Error {}

    @MainActor private struct Fixture {
        let root: URL
        let suite = "SubtitleMatchTests.\(UUID().uuidString)"
        let defaults: UserDefaults
        let items: [MoongateCore.LibraryItem]

        init() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            self.root = root
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            items = try ["first", "second"].map { name in
                let artifacts = [
                    try LibraryArtifact(role: .subtitleDocument, relativePath: "\(name).subtitles.json"),
                    try LibraryArtifact(role: .video, relativePath: "\(name).mp4"),
                ]
                let version = LibraryVersion(number: 1, processing: .init(
                    state: .completed, stage: .complete, progress: 1, configuration: .init(outputFormat: "original")
                ), artifacts: artifacts, rootPath: root.path)
                return MoongateCore.LibraryItem(title: "Clip", versions: [version])
            } + [
                MoongateCore.LibraryItem(title: "Needle in a title"),
                MoongateCore.LibraryItem(title: "Tag match", tags: ["needle"]),
            ]
            try write([
                .init(start: 22, end: 24, original: "A later needle"),
                .init(start: -2, end: -1, original: "An invalid needle"),
                .init(start: 5.125, end: 6, original: "Unmatched line\nNeedle in Café"),
            ], path: "first.subtitles.json")
            try write([.init(start: 73.5, end: 74, original: "Original caption", translation: "A translated Needle")],
                      path: "second.subtitles.json")
            for name in ["first", "second"] {
                try Data("synthetic media placeholder".utf8).write(to: root.appendingPathComponent("\(name).mp4"))
            }
        }

        func write(_ cues: [SubtitleDocument.Cue], path: String) throws {
            let document = SubtitleDocument(targetLanguage: "en", style: .bilingual, cues: cues)
            try JSONEncoder().encode(document).write(to: root.appendingPathComponent(path), options: .atomic)
        }

        func openLibrary(named name: String = "main", playerWindow: PlayerWindowModel? = nil)
            async throws -> (LibraryWorkspaceModel, BrowseModel) {
            let store = LibraryStore(directory: root.appendingPathComponent(name))
            try await store.save(LibraryEnvelope(items: items))
            let workspace = LibraryWorkspaceModel(model: ViewModel(updater: UpdateService(startsUpdater: false)), store: store)
            for _ in 0..<200 where !workspace.isLoaded { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(workspace.isLoaded)
            let browse = BrowseModel(workspace: workspace, localizer: Localizer(language: .en), defaults: defaults,
                                     playerWindow: playerWindow)
            return (workspace, browse)
        }

        func remove() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
