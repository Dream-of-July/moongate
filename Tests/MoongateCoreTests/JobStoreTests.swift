import Foundation
import XCTest
@testable import MoongateCore

/// `jobs.json` (M4b S4): the record of each started, unfinished task, written next to
/// the library in a temporary folder here.
@MainActor
final class JobStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("job-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Store

    func testRecordsRoundTrip() async throws {
        let store = JobStore(directory: directory)
        let record = try XCTUnwrap(JobRecord(item: makeItem(stage: .downloading)))

        try await store.replaceAll([record])
        let snapshot = await store.load()

        XCTAssertEqual(snapshot.records, [record])
        XCTAssertFalse(snapshot.isReadOnly)
        XCTAssertEqual(snapshot.undecodableJobIDs, [])
        XCTAssertEqual(store.fileURL.lastPathComponent, "jobs.json")
        XCTAssertEqual(store.fileURL.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
    }

    func testFieldsAndKeysThisVersionDoesNotKnowAreKept() async throws {
        let store = JobStore(directory: directory)
        let record = try XCTUnwrap(JobRecord(item: makeItem(stage: .downloading)))
        try await store.replaceAll([record])

        var top = try readTop()
        var jobs = try XCTUnwrap(top["jobs"] as? [[String: Any]])
        jobs[0]["fromANewerBuild"] = ["checkpoint": 3]
        top["jobs"] = jobs
        top["alsoNew"] = true
        try JSONSerialization.data(withJSONObject: top).write(to: store.fileURL)

        var changed = record
        changed.stage = .translating
        try await store.replaceAll([changed])

        let written = try readTop()
        XCTAssertEqual(written["alsoNew"] as? Bool, true)
        let job = try XCTUnwrap((written["jobs"] as? [[String: Any]])?.first)
        XCTAssertEqual((job["fromANewerBuild"] as? [String: Any])?["checkpoint"] as? Int, 3)
        XCTAssertEqual(job["stage"] as? String, "translating")
        let reloaded = await store.load()
        XCTAssertEqual(reloaded.records.first?.stage, .translating)
    }

    func testAClearedFieldIsNotResurrectedByTheMerge() async throws {
        let store = JobStore(directory: directory)
        var record = try XCTUnwrap(JobRecord(item: makeItem(stage: .translating)))
        record.translatedSubtitle = "/tmp/a.zh.srt"
        try await store.replaceAll([record])
        record.translatedSubtitle = nil
        try await store.replaceAll([record])

        let reloaded = await store.load()
        XCTAssertNil(reloaded.records.first?.translatedSubtitle)
    }

    func testAFileFromANewerSchemaIsReadOnly() async throws {
        let store = JobStore(directory: directory)
        let newer = Data(#"{"schemaVersion": 99, "jobs": [{"id": "x"}]}"#.utf8)
        try newer.write(to: store.fileURL)

        let snapshot = await store.load()
        XCTAssertTrue(snapshot.isReadOnly)
        XCTAssertEqual(snapshot.records, [])

        let record = try XCTUnwrap(JobRecord(item: makeItem(stage: .downloading)))
        let wrote = try await store.replaceAll([record])
        XCTAssertFalse(wrote)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), newer, "A newer file is never rewritten")
    }

    func testADamagedFileIsMovedAsideNotDeleted() async throws {
        let store = JobStore(directory: directory)
        let damaged = Data("{ not json".utf8)
        try damaged.write(to: store.fileURL)

        let snapshot = await store.load()
        XCTAssertEqual(snapshot.records, [])
        let damagedURL = await store.damagedFileURL
        let moved = try XCTUnwrap(damagedURL)
        XCTAssertTrue(moved.lastPathComponent.hasPrefix("jobs.corrupt-"))
        XCTAssertEqual(try Data(contentsOf: moved), damaged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testAnUndecodableRecordIsReportedAndTheOthersStillLoad() async throws {
        let store = JobStore(directory: directory)
        let good = try XCTUnwrap(JobRecord(item: makeItem(stage: .downloading)))
        try await store.replaceAll([good])
        var top = try readTop()
        var jobs = try XCTUnwrap(top["jobs"] as? [[String: Any]])
        let badID = UUID()
        jobs.append(["id": badID.uuidString, "stage": "somethingNew"])
        top["jobs"] = jobs
        try JSONSerialization.data(withJSONObject: top).write(to: store.fileURL)

        let snapshot = await store.load()
        XCTAssertEqual(snapshot.records.map(\.id), [good.id])
        XCTAssertEqual(snapshot.undecodableJobIDs, [badID])
    }

    func testTheFileIsReplacedAtomicallyAndPrivate() async throws {
        let store = JobStore(directory: directory)
        let record = try XCTUnwrap(JobRecord(item: makeItem(stage: .downloading)))
        try await store.replaceAll([record])
        try await store.replaceAll([record, try XCTUnwrap(JobRecord(item: makeItem(stage: .burning)))])

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(names.filter { $0.hasSuffix(".tmp") }, [], "No temporary file is left behind")
        let permissions = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
    }

    // MARK: - What a record holds

    func testARecordNeverHoldsAKeyACookiePathOrALogin() throws {
        var settings = AppSettings(
            translationBaseURL: "https://gateway-user:gateway-pass@gateway.example.com/v1?key=GATEWAYKEY",
            translationAuthToken: "sk-FAKE-translation-0001",
            aiAuthToken: "sk-FAKE-ai-0002",
            summaryAuthToken: "sk-FAKE-summary-0003",
            cloudASRAuthToken: "sk-FAKE-cloud-0004"
        )
        settings.aiBaseURL = "https://ai-user:ai-pass@ai.example.com"
        settings.summaryBaseURL = "https://sum-user:sum-pass@summary.example.com"
        settings.cloudASRBaseURL = "https://asr-user:asr-pass@asr.example.com/?token=ASRTOKEN"
        let item = makeItem(
            stage: .downloading,
            url: "https://alice:hunter2@www.youtube.com/watch?v=abc123&token=SIGNED&si=TRACK#access_token=FRAG",
            settings: settings,
            thumbnail: URL(string: "https://i.example.com/t.jpg?Expires=1&Signature=THUMBSIG")!,
            trackMetadata: ["manifest": "https://u:p@cdn.example.com/s.m3u8?auth=MANIFESTKEY"]
        )
        let record = try XCTUnwrap(JobRecord(item: item))
        let json = String(decoding: try JobStore.encoder().encode(record), as: UTF8.self)

        for secret in [
            "sk-FAKE", "GATEWAYKEY", "ASRTOKEN", "gateway-pass", "ai-pass", "sum-pass", "asr-pass",
            "alice", "hunter2", "SIGNED", "TRACK", "FRAG", "THUMBSIG", "MANIFESTKEY", "u:p@",
            "AuthToken", "BaseURL", "cookies", AppSettings.cookieDirectory.path,
        ] {
            XCTAssertFalse(json.contains(secret), "jobs.json must not contain \(secret)")
        }
        XCTAssertNil(json.range(of: #"[A-Za-z0-9._-]+:[^/@\s"]+@"#, options: .regularExpression), "No user:pass@ anywhere")
        XCTAssertEqual(record.request.url, "https://www.youtube.com/watch?v=abc123")
        XCTAssertFalse(record.sourceURLIsReplayable, "A link that lost its login or a query item is not replayed")

        // What a resumed run needs stays.
        let restored = try XCTUnwrap(record.runSettings)
        XCTAssertEqual(restored.translationTargetLanguage, settings.translationTargetLanguage)
        XCTAssertEqual(restored.subtitleStyle, settings.subtitleStyle)
        XCTAssertEqual(restored.translationAuthToken, "")
        XCTAssertEqual(restored.cloudASRAuthToken, "")
    }

    func testTheURLRuleKeepsOnlyWhatSaysWhichVideo() {
        XCTAssertEqual(
            JobURLSanitizer.sanitize("https://www.youtube.com/watch?v=abc&list=PL1&si=x"),
            .init(url: "https://www.youtube.com/watch?v=abc&list=PL1", isReplayable: false)
        )
        XCTAssertEqual(
            JobURLSanitizer.sanitize("https://m.youtube.com/watch?v=abc"),
            .init(url: "https://m.youtube.com/watch?v=abc", isReplayable: true)
        )
        XCTAssertEqual(
            JobURLSanitizer.sanitize("https://youtu.be/abc?t=12"),
            .init(url: "https://youtu.be/abc?t=12", isReplayable: true)
        )
        XCTAssertEqual(
            JobURLSanitizer.sanitize("https://www.bilibili.com/video/BV1xx?p=2&spm_id_from=333"),
            .init(url: "https://www.bilibili.com/video/BV1xx?p=2", isReplayable: false)
        )
        XCTAssertEqual(
            JobURLSanitizer.sanitize("https://example.com/v/1"),
            .init(url: "https://example.com/v/1", isReplayable: true)
        )
        XCTAssertEqual(
            JobURLSanitizer.sanitize("https://example.com/play?id=7"),
            .init(url: "https://example.com/play", isReplayable: false),
            "An unknown host keeps no query: it could hold a token"
        )
        XCTAssertFalse(JobURLSanitizer.sanitize("not a url").isReplayable)
    }

    func testOnlyStartedUnfinishedTasksAreRecorded() {
        XCTAssertNil(JobRecord(item: makeItem(stage: .queued, started: false)), "A draft that never started")
        XCTAssertNotNil(JobRecord(item: makeItem(stage: .queued, started: true)), "Started, waiting for a slot")
        XCTAssertNotNil(JobRecord(item: makeItem(stage: .downloading)))
        XCTAssertNotNil(JobRecord(item: makeItem(stage: .translating)))
        XCTAssertNotNil(JobRecord(item: makeItem(stage: .burning)))
        XCTAssertNil(JobRecord(item: makeItem(stage: .cancelling)), "The person stopped it")
        XCTAssertNil(JobRecord(item: makeItem(stage: .done)))
        XCTAssertNil(JobRecord(item: makeItem(stage: .failed("x"))))
        XCTAssertNil(JobRecord(item: makeItem(stage: .cancelled)))
    }

    // MARK: - Recorder

    func testTheRecorderFollowsTheRunnerAndDropsFinishedTasks() async throws {
        let store = JobStore(directory: directory)
        let runner = PipelineRunner(engine: UnusedJobEngine(), needsHEVCRelabel: { _ in false })
        let recorder = PipelineJobRecorder(store: store, debounceSeconds: 60)
        runner.jobRecorder = recorder

        let running = makeItem(stage: .downloading)
        let draft = makeItem(stage: .queued, started: false)
        runner.items = [running, draft]
        await recorder.flush()
        var snapshot = await store.load()
        XCTAssertEqual(snapshot.records.map(\.id), [running.id])

        runner.items[0].stage = .done
        await recorder.flush()
        snapshot = await store.load()
        XCTAssertEqual(snapshot.records, [], "A finished task leaves jobs.json")
    }

    func testTheRecorderWritesAfterTheDebounceOnItsOwn() async throws {
        let store = JobStore(directory: directory)
        let recorder = PipelineJobRecorder(store: store, debounceSeconds: 0.05)
        recorder.observe([makeItem(stage: .downloading)])
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !FileManager.default.fileExists(atPath: store.fileURL.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let snapshot = await store.load()
        XCTAssertEqual(snapshot.records.count, 1)
    }

    func testAGracefulQuitDiscardsTheRecordsAndLaterWritesAreIgnored() async throws {
        let store = JobStore(directory: directory)
        let recorder = PipelineJobRecorder(store: store, debounceSeconds: 60)
        recorder.observe([makeItem(stage: .downloading)])
        await recorder.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))

        recorder.discardForGracefulQuit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))

        recorder.observe([makeItem(stage: .burning)])
        await recorder.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    // MARK: - Fixtures

    private func readTop() throws -> [String: Any] {
        let data = try Data(contentsOf: directory.appendingPathComponent("jobs.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func makeItem(
        stage: PipelineRunner.ItemStage,
        started: Bool = true,
        url: String = "https://www.youtube.com/watch?v=abc123",
        settings: AppSettings = AppSettings(),
        thumbnail: URL? = nil,
        trackMetadata: [String: String] = [:]
    ) -> PipelineItem {
        let track = SubtitleChoice(languageCode: "en", label: "English", sourceKind: .manual, metadata: trackMetadata)
        let request = DownloadRequest(
            url: url,
            videoID: "abc123",
            formatID: "best",
            subtitleLangs: ["en"],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            destinationDirectory: directory,
            preferredTitle: "A title"
        )
        let info = VideoInfo(
            sourceURL: url, videoID: "abc123", title: "A title", durationText: "1:00",
            thumbnailURL: thumbnail, uploader: nil,
            formats: [FormatChoice(id: "best", label: "Best", estimatedBytes: 1_000)], subtitles: []
        )
        let id = UUID()
        return PipelineItem(
            id: id,
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: info.title,
            thumbnailURL: thumbnail,
            info: info,
            request: request,
            chineseMode: .burnIn,
            settings: settings,
            stage: stage,
            progress: nil,
            overallProgress: nil,
            speedText: nil,
            remainingSeconds: nil,
            progressPhase: nil,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: true),
            workPlan: TaskWorkPlan(queuePlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: true)),
            statusText: nil,
            resultFiles: [],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false,
            task: started ? Task {} : nil
        )
    }
}

private struct UnusedJobEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        throw MoongateError.downloadFailed("not used")
    }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}
