import Foundation
import MoongateMobileCore
import XCTest
@testable import Moongate
@testable import MoongateCore

/// The note a failed 2K/4K playback conversion leaves ("没能转成 H.265，保留了原文件")
/// lived only on the queue item, so after a restart the library said nothing about a
/// video kept in a codec this Mac may not play. It is now kept on the library version
/// (and on the job record of an unfinished task) and shown again after a restart.
@MainActor
final class PlaybackConversionNotePersistenceTests: XCTestCase {
    private let localizer = Localizer(language: .zhHans)
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-note-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Library version

    func testAVersionKeepsTheNoteThroughItsJSON() throws {
        let version = LibraryVersion(number: 1, processing: completed(), playbackConversionKeptOriginal: true)

        let data = try JSONEncoder().encode(version)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["playbackConversionKeptOriginal"] as? Bool, true)

        let decoded = try JSONDecoder().decode(LibraryVersion.self, from: data)
        XCTAssertEqual(decoded.playbackConversionKeptOriginal, true)
        XCTAssertEqual(decoded, version)
    }

    func testAVersionWithoutTheNoteIsWrittenAndReadAsBefore() throws {
        let version = LibraryVersion(number: 1, processing: completed())
        let data = try JSONEncoder().encode(version)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["playbackConversionKeptOriginal"], "No new key on versions that never needed it")

        // A record written before the key existed.
        let decoded = try JSONDecoder().decode(LibraryVersion.self, from: data)
        XCTAssertNil(decoded.playbackConversionKeptOriginal)

        // Only true counts; false and a value of the wrong type read as no note.
        for stored in [false as Any, "yes" as Any] {
            var raw = json
            raw["playbackConversionKeptOriginal"] = stored
            let reread = try JSONDecoder().decode(
                LibraryVersion.self, from: JSONSerialization.data(withJSONObject: raw)
            )
            XCTAssertNil(reread.playbackConversionKeptOriginal)
        }
        XCTAssertNil(LibraryVersion(number: 1, processing: completed(), playbackConversionKeptOriginal: false)
            .playbackConversionKeptOriginal)
    }

    /// Builds that predate the key decode versions the same way they decode any key they
    /// do not know: they skip it. The library store also carries it through their writes.
    func testAKeyAVersionDoesNotKnowDoesNotStopItFromReading() throws {
        let data = try JSONEncoder().encode(LibraryVersion(number: 1, processing: completed()))
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        raw["fromANewerBuild"] = true
        let decoded = try JSONDecoder().decode(LibraryVersion.self, from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(decoded.number, 1)
    }

    func testTheLibraryFileKeepsTheNote() async throws {
        let store = LibraryStore(directory: directory)
        let item = LibraryItem(
            title: "4K",
            versions: [LibraryVersion(number: 1, processing: completed(), playbackConversionKeptOriginal: true)]
        )
        try await store.save(LibraryEnvelope(items: [item]))

        let reloaded = try await LibraryStore(directory: directory).load()
        XCTAssertEqual(reloaded.items.first?.latestVersion?.playbackConversionKeptOriginal, true)

        var cleared = reloaded
        cleared.items[0].versions[0].playbackConversionKeptOriginal = nil
        try await store.save(cleared)
        let again = try await LibraryStore(directory: directory).load()
        XCTAssertNil(again.items.first?.latestVersion?.playbackConversionKeptOriginal, "A cleared note does not come back")
    }

    // MARK: Queue → library

    func testTheTasksNoteIsSavedOnItsVersionAndClearedWhenTheTaskResetsIt() {
        var item = makeItem()
        item.stage = .done
        item.playbackConversionNote = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
        var library = LibraryEnvelope()

        LibraryWorkspaceModel.record([item], into: &library)
        XCTAssertEqual(library.items.first?.latestVersion?.playbackConversionKeptOriginal, true)

        // A retry, or a later conversion that worked, sets the item's note back to nil.
        item.playbackConversionNote = nil
        LibraryWorkspaceModel.record([item], into: &library)
        XCTAssertNil(library.items.first?.latestVersion?.playbackConversionKeptOriginal)

        // And a conversion that fails again sets it again.
        item.playbackConversionNote = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
        LibraryWorkspaceModel.record([item], into: &library)
        XCTAssertEqual(library.items.first?.latestVersion?.playbackConversionKeptOriginal, true)
    }

    /// A reprocess that reuses v1's video becomes v2 with the note, so the card, which
    /// reads the latest version, keeps saying the original was kept.
    func testAReprocessVersionThatReusesTheVideoKeepsTheNote() {
        var first = makeItem()
        first.stage = .done
        first.playbackConversionNote = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
        var library = LibraryEnvelope()
        LibraryWorkspaceModel.record([first], into: &library)

        let runner = PipelineRunner(engine: UnusedEngine(), needsHEVCRelabel: { _ in false }, concurrencySettings: AppSettings())
        let reprocessID = runner.enqueueReprocess(
            info: first.info, request: first.request, chineseMode: .srtOnly, settings: AppSettings(),
            existingFiles: [], libraryItemID: first.libraryItemID, libraryVersionID: UUID(),
            reuseExistingArtifacts: true, playbackConversionKeptOriginal: true, startImmediately: false
        )
        var second = runner.items.first { $0.id == reprocessID }!
        second.stage = .done
        LibraryWorkspaceModel.record([first, second], into: &library)

        XCTAssertEqual(library.items.count, 1)
        XCTAssertEqual(library.items.first?.versions.count, 2)
        XCTAssertEqual(library.items.first?.latestVersion?.id, second.libraryVersionID)
        XCTAssertEqual(library.items.first?.latestVersion?.playbackConversionKeptOriginal, true)
    }

    /// The library reprocess hands the source version's note to the new task only when
    /// the new version reuses that video.
    func testTheLibraryReprocessPassesTheNoteOnlyWhenItReusesTheVideo() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Moongate/ViewModel.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "func enqueueLibraryReprocess"))
        let body = source[start.lowerBound...]
        let call = try XCTUnwrap(body.range(of: "queue.enqueueReprocess("))
        let tail = body[call.lowerBound...].prefix(800)
        XCTAssertTrue(tail.contains("playbackConversionKeptOriginal: reuseExistingArtifacts"))
        XCTAssertTrue(tail.contains("sourceVersion.playbackConversionKeptOriginal == true"))
    }

    func testATaskWithoutTheNoteLeavesTheVersionAsBefore() {
        var item = makeItem()
        item.stage = .done
        var library = LibraryEnvelope()
        LibraryWorkspaceModel.record([item], into: &library)
        XCTAssertNil(library.items.first?.latestVersion?.playbackConversionKeptOriginal)
    }

    // MARK: What the window shows

    func testAfterARestartTheCardStillSaysTheOriginalWasKept() {
        let library = LibraryItem(
            title: "4K",
            versions: [LibraryVersion(number: 1, processing: completed(), playbackConversionKeptOriginal: true)]
        )
        let card = BrowseModel.card(
            for: library, processing: library.latestVersion?.processing, details: nil, localizer: localizer
        )
        XCTAssertEqual(card.note, localizer.t(L.Queue.playbackConversionKeptOriginal))
        XCTAssertNil(card.failure)
    }

    func testTheSavedNoteIsShownOnlyOnAFinishedVideo() {
        var running = completed()
        running.state = .translating
        running.stage = .translate
        let library = LibraryItem(
            title: "4K",
            versions: [LibraryVersion(number: 1, processing: running, playbackConversionKeptOriginal: true)]
        )
        let card = BrowseModel.card(for: library, processing: running, details: nil, localizer: localizer)
        XCTAssertNil(card.note)
    }

    func testWhileTheTaskIsInTheQueueItsOwnNoteSpeaks() {
        var item = makeItem()
        item.stage = .done
        let library = LibraryItem(
            title: "4K",
            versions: [LibraryVersion(number: 1, processing: completed(), playbackConversionKeptOriginal: true)]
        )
        // The live task no longer has the note (it was retried and converted): nothing shows.
        let card = BrowseModel.card(
            for: library,
            processing: completed(),
            details: LibraryWorkspaceModel.liveDetails(for: item),
            localizer: localizer
        )
        XCTAssertNil(card.note)

        item.playbackConversionNote = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
        let live = BrowseModel.card(
            for: library,
            processing: completed(),
            details: LibraryWorkspaceModel.liveDetails(for: item),
            localizer: localizer
        )
        XCTAssertEqual(live.note, CoreL10n.t(L.Queue.playbackConversionKeptOriginal))
    }

    // MARK: Job record

    func testAJobRecordKeepsTheNoteThroughJobsJSON() async throws {
        var item = makeItem()
        item.stage = .translating
        item.playbackConversionNote = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
        let record = try XCTUnwrap(JobRecord(item: item))
        XCTAssertEqual(record.playbackConversionKeptOriginal, true)

        let store = JobStore(directory: directory)
        try await store.replaceAll([record])
        let snapshot = await store.load()
        XCTAssertEqual(snapshot.records, [record])

        let data = try Data(contentsOf: store.fileURL)
        let top = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let job = try XCTUnwrap((top["jobs"] as? [[String: Any]])?.first)
        XCTAssertEqual(job["playbackConversionKeptOriginal"] as? Bool, true)
    }

    func testAJobRecordWithoutTheKeyStillReads() throws {
        var item = makeItem()
        item.stage = .translating
        let record = try XCTUnwrap(JobRecord(item: item))
        XCTAssertNil(record.playbackConversionKeptOriginal)

        let encoder = JobStore.encoder()
        let data = try encoder.encode(record)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["playbackConversionKeptOriginal"], "Written exactly as before when there is no note")

        let decoded = try JobStore.decoder().decode(JobRecord.self, from: data)
        XCTAssertNil(decoded.playbackConversionKeptOriginal)
        XCTAssertEqual(decoded, record)
    }

    // MARK: Fixtures

    private func completed() -> ProcessingSummary {
        ProcessingSummary(
            state: .completed, stage: .complete, progress: 1, updatedAt: Date(timeIntervalSince1970: 100)
        )
    }

    private func makeItem() -> QueueManager.QueueItem {
        QueueManager.QueueItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: "4K",
            thumbnailURL: nil,
            info: VideoInfo(
                sourceURL: "https://www.youtube.com/watch?v=abc123", videoID: "abc123", title: "4K",
                durationText: nil, thumbnailURL: nil, uploader: nil, formats: [], subtitles: []
            ),
            request: DownloadRequest(
                url: "https://www.youtube.com/watch?v=abc123", videoID: "abc123", formatID: "best",
                subtitleLangs: [], autoSubtitleLangs: [],
                destinationDirectory: directory
            ),
            chineseMode: .srtOnly,
            settings: AppSettings(),
            stage: .queued,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: false),
            workPlan: TaskWorkPlan(queuePlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: false)),
            resultFiles: [],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
    }
}

private struct UnusedEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        throw MoongateError.analyzeFailed("not used")
    }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}
