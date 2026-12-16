import XCTest
@testable import Moongate
@testable import MoongateCore

@MainActor
final class QueueManagerLifecycleTests: XCTestCase {
    func testQueuedEnqueueDoesNotStartUntilExplicitlyStarted() async throws {
        let engine = ControlledDownloadEngine(mode: .immediate(makeDownloadResult()))
        let queue = QueueManager(engine: engine)

        let id = queue.enqueue(
            info: makeVideoInfo(),
            request: makeRequest(),
            chineseMode: .off,
            settings: AppSettings(),
            startImmediately: false
        )

        await Task.yield()

        let downloadCallCount = await engine.downloadCallCount
        XCTAssertEqual(downloadCallCount, 0)
        let item = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertTrue(item.stage == QueueManager.ItemStage.queued)
        XCTAssertNil(item.task)
    }

    func testQueuedConfigurationUpdatesPlansAndKeepsLibraryIdentities() throws {
        let queue = QueueManager(engine: ControlledDownloadEngine(mode: .immediate(makeDownloadResult())))
        let id = queue.enqueue(
            info: makeVideoInfo(),
            request: makeRequest(),
            chineseMode: .off,
            settings: AppSettings(),
            startImmediately: false
        )
        let initial = try XCTUnwrap(queue.items.first { $0.id == id })
        let updatedRequest = makeRequest(
            url: "https://example.com/updated-source",
            formatID: "updated-format",
            outputFormat: .mp4H264
        )
        let updatedSettings = AppSettings(maxConcurrentDownloads: 1, maxConcurrentBurns: 1)

        XCTAssertTrue(queue.updateQueuedConfiguration(
            id: id,
            request: updatedRequest,
            mode: .burnIn,
            settings: updatedSettings
        ))

        let updated = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertEqual(updated.libraryItemID, initial.libraryItemID)
        XCTAssertEqual(updated.libraryVersionID, initial.libraryVersionID)
        XCTAssertEqual(updated.request.url, "https://example.com/updated-source")
        XCTAssertEqual(updated.request.formatID, "updated-format")
        XCTAssertEqual(updated.chineseMode, .burnIn)
        XCTAssertEqual(updated.settings, updatedSettings)
        XCTAssertEqual(updated.progressPlan.phases, [.download, .transcode, .translate, .burn])
        XCTAssertEqual(updated.workPlan.phases.map(\.phase), [.download, .transcode, .translate, .burn])
    }

    func testForceLocalDraftWithoutReusableSubtitleShowsActionableSetupMessage() async throws {
        let engine = ControlledDownloadEngine(mode: .immediate(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let localTrack = SubtitleChoice(
            languageCode: "en",
            label: "English · Local recognition",
            sourceKind: .localASR
        )
        let request = DownloadRequest(
            url: "https://example.com/local-asr",
            videoID: "queue-lifecycle-video",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [localTrack],
            primarySubtitleTrackID: localTrack.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: FileManager.default.temporaryDirectory
        )
        let id = queue.enqueue(
            info: makeVideoInfo(),
            request: request,
            chineseMode: .srtOnly,
            settings: AppSettings(
                localASREnabled: true,
                localASRModelID: "whisper.cpp:not-installed"
            ),
            startImmediately: false
        )

        XCTAssertFalse(queue.start(id: id))
        let item = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertTrue(item.isDeferredDraft)
        XCTAssertTrue(item.statusText?.contains("本机识别还没启用") == true)
        XCTAssertTrue(item.statusText?.contains("视频自带的字幕") == true)
        XCTAssertTrue(item.statusText?.contains("字幕与翻译") == true)
        XCTAssertFalse(item.statusText?.contains("准备中心") == true)
        XCTAssertFalse(item.statusText?.lowercased().contains("whisper") == true)
        XCTAssertFalse(item.statusText?.lowercased().contains("runtime") == true)
        XCTAssertFalse(item.statusText?.contains("模型") == true)
        let downloadCallCount = await engine.downloadCallCount
        XCTAssertEqual(downloadCallCount, 0)
    }

    func testDeferredLocalASRReprocessReusesExistingSubtitleWithoutGenerator() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-local-asr-reuse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let video = directory.appendingPathComponent("reused-local-asr.mp4")
        try Data().write(to: video)
        let subtitle = directory.appendingPathComponent("reused-local-asr.local-asr.en.srt")
        try healthyLocalASRSubtitle().write(to: subtitle, atomically: true, encoding: .utf8)

        let track = SubtitleChoice(
            languageCode: "en",
            label: "English · Local recognition",
            sourceKind: .localASR
        )
        let request = DownloadRequest(
            url: "https://example.com/reuse-local-asr",
            videoID: "queue-lifecycle-reuse",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: directory
        )
        let engine = ControlledDownloadEngine(mode: .immediate(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let id = queue.enqueueReprocess(
            info: makeVideoInfo(),
            request: request,
            chineseMode: .off,
            settings: AppSettings(localASREnabled: true),
            existingFiles: [video, subtitle],
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            startImmediately: false
        )

        XCTAssertTrue(queue.start(id: id))
        try await waitForStage(.done, id: id, in: queue)

        let completed = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertTrue(completed.resultFiles.contains(subtitle))
        XCTAssertNil(completed.executedModels.transcription)
        let downloadCallCount = await engine.downloadCallCount
        XCTAssertEqual(downloadCallCount, 0)
    }

    func testLocalASRReprocessRefreshesStaleSourceSubtitleBeforeReusingIt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-local-asr-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let video = directory.appendingPathComponent("refreshed-local-asr.mp4")
        try Data().write(to: video)
        let subtitle = directory.appendingPathComponent("refreshed-local-asr.local-asr.en.srt")
        try healthyLocalASRSubtitle().write(to: subtitle, atomically: true, encoding: .utf8)
        let replanned = healthyLocalASRSubtitle()
            .replacingOccurrences(of: "short introduction", with: "brief introduction")

        let track = SubtitleChoice(
            languageCode: "en",
            label: "English · Local recognition",
            sourceKind: .localASR
        )
        let request = DownloadRequest(
            url: "https://example.com/refresh-local-asr",
            videoID: "queue-lifecycle-refresh",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: directory
        )
        let generator = RefreshingLocalASRGenerator(replannedText: replanned)
        let engine = ControlledDownloadEngine(mode: .immediate(makeDownloadResult()))
        let queue = QueueManager(engine: engine, localASRGenerator: generator)
        let id = queue.enqueueReprocess(
            info: makeVideoInfo(),
            request: request,
            chineseMode: .off,
            settings: AppSettings(localASREnabled: true),
            existingFiles: [video, subtitle],
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            startImmediately: false
        )

        XCTAssertTrue(queue.start(id: id))
        try await waitForStage(.done, id: id, in: queue)

        let completed = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertTrue(completed.resultFiles.contains(subtitle))
        XCTAssertEqual(generator.refreshedSubtitles, [subtitle])
        XCTAssertEqual(generator.generateCallCount, 0, "re-planning must not run recognition again")
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), replanned)
    }

    /// Reprocessing with another recognition model: the new version starts from the
    /// files a reprocess that recognizes again copies, so recognition really runs, the
    /// subtitle is the new model's, and the library names the model that ran.
    func testReprocessWithAnotherModelRecognizesAgainAndRecordsThatModel() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-reprocess-model-\(UUID().uuidString)", isDirectory: true)
        let v1 = root.appendingPathComponent("v1", isDirectory: true)
        try FileManager.default.createDirectory(at: v1, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: v1.appendingPathComponent("Talk.mp4"))
        try healthyLocalASRSubtitle().write(to: v1.appendingPathComponent("Talk.local-asr.en.srt"), atomically: true, encoding: .utf8)
        try "1\n00:00:00,000 --> 00:00:01,000\n旧的\n".write(
            to: v1.appendingPathComponent("Talk.local-asr.en.zh-Hans.srt"), atomically: true, encoding: .utf8
        )
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(
                state: .completed, stage: .complete, progress: 1,
                configuration: .init(subtitleMode: "off", subtitleSource: "localASR", transcriptionModel: "whisper.cpp:small-q5_1")
            ),
            artifacts: [
                try LibraryArtifact(role: .video, relativePath: "Talk.mp4"),
                try LibraryArtifact(role: .sourceSubtitle, relativePath: "Talk.local-asr.en.srt"),
                try LibraryArtifact(role: .translatedSubtitle, relativePath: "Talk.local-asr.en.zh-Hans.srt"),
            ]
        )
        let toCopy = ReprocessWorkspace.localReprocessArtifacts(
            from: version, requiresCleanVideo: false, dropsRecognizedSubtitles: true
        ).map { v1.appendingPathComponent($0.relativePath) }
        let v2 = try ReprocessWorkspace.createVersionDirectory(beside: v1, versionNumber: 2)
        let files = try ReprocessWorkspace.copyArtifacts(toCopy, to: v2)
        XCTAssertEqual(files.map(\.lastPathComponent), ["Talk.mp4"])

        let track = ReprocessWorkspace.subtitleTrack(kind: .localASR, file: nil, finishedTranslationLanguage: nil)
        let request = DownloadRequest(
            url: "moongate-library://\(UUID().uuidString)",
            videoID: "library-model-change",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: track.languageCode,
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: v2
        )
        var settings = AppSettings(localASREnabled: true)
        settings.localASRModelID = "whisper.cpp:large-v3-q5_0"
        let generator = TaggedLocalASRGenerator(tag: "large")
        let queue = QueueManager(
            engine: ControlledDownloadEngine(mode: .immediate(makeDownloadResult())),
            localASRGenerator: generator
        )
        let id = queue.enqueueReprocess(
            info: makeVideoInfo(),
            request: request,
            chineseMode: .off,
            settings: settings,
            existingFiles: files,
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            startImmediately: false
        )

        XCTAssertTrue(queue.start(id: id))
        try await waitForStage(.done, id: id, in: queue)

        let completed = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertEqual(generator.callCount, 1, "the new model must recognize the speech")
        let subtitle = try XCTUnwrap(completed.resultFiles.first { $0.lastPathComponent.contains(".local-asr.") })
        XCTAssertEqual(subtitle.deletingLastPathComponent().standardizedFileURL, v2.standardizedFileURL)
        XCTAssertTrue(try String(contentsOf: subtitle, encoding: .utf8).contains("large"))
        XCTAssertEqual(
            LibraryWorkspaceModel.recordedProcessing(for: completed).configuration.transcriptionModel,
            "whisper.cpp:large-v3-q5_0"
        )
    }

    /// A reprocess that keeps the recognized subtitle (a new style, a new translation)
    /// names the model that made it, not the model the settings name now.
    func testReprocessThatReusesTheSubtitleRecordsTheModelThatMadeIt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-reprocess-inherit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let video = directory.appendingPathComponent("Talk.mp4")
        try Data().write(to: video)
        let subtitle = directory.appendingPathComponent("Talk.local-asr.en.srt")
        try healthyLocalASRSubtitle().write(to: subtitle, atomically: true, encoding: .utf8)
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        let request = DownloadRequest(
            url: "moongate-library://\(UUID().uuidString)",
            videoID: "library-model-inherit",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: directory
        )
        var settings = AppSettings(localASREnabled: true)
        settings.localASRModelID = "whisper.cpp:large-v3-q5_0"
        let generator = TaggedLocalASRGenerator(tag: "unused")
        let queue = QueueManager(
            engine: ControlledDownloadEngine(mode: .immediate(makeDownloadResult())),
            localASRGenerator: generator
        )
        let id = queue.enqueueReprocess(
            info: makeVideoInfo(),
            request: request,
            chineseMode: .off,
            settings: settings,
            existingFiles: [video, subtitle],
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            inheritedTranscriptionModel: "whisper.cpp:small-q5_1",
            startImmediately: false
        )

        XCTAssertTrue(queue.start(id: id))
        try await waitForStage(.done, id: id, in: queue)
        let completed = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertEqual(generator.callCount, 0)
        XCTAssertNil(completed.executedModels.transcription)
        XCTAssertEqual(
            LibraryWorkspaceModel.recordedProcessing(for: completed).configuration.transcriptionModel,
            "whisper.cpp:small-q5_1"
        )
    }

    /// No recognition ran and none is inherited: no model is named (never a placeholder).
    func testATaskThatHasNotRecognizedYetNamesNoModel() {
        let queue = QueueManager(engine: ControlledDownloadEngine(mode: .immediate(makeDownloadResult())))
        var settings = AppSettings(localASREnabled: true)
        settings.localASRModelID = ""
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        var request = makeRequest()
        request = DownloadRequest(
            url: request.url, videoID: request.videoID, formatID: request.formatID,
            subtitleLangs: [], autoSubtitleLangs: [], subtitleTracks: [track],
            primarySubtitleTrackID: track.id, preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR, destinationDirectory: request.destinationDirectory
        )
        let id = queue.enqueue(info: makeVideoInfo(), request: request, chineseMode: .srtOnly, settings: settings, startImmediately: false)
        let item = try? XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertNotNil(item)
        if let item {
            XCTAssertNil(LibraryWorkspaceModel.recordedProcessing(for: item).configuration.transcriptionModel)
        }
    }

    func testRetryClearsPreviousExecutedModelsBeforeNewAttemptStarts() async throws {
        let engine = ControlledDownloadEngine(mode: .suspended(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let id = queue.enqueue(
            info: makeVideoInfo(),
            request: makeRequest(),
            chineseMode: .off,
            settings: AppSettings(),
            startImmediately: false
        )
        let index = try XCTUnwrap(queue.items.firstIndex { $0.id == id })
        queue.items[index].stage = .failed("previous attempt failed")
        queue.items[index].executedModels = LibraryActualModels(
            transcription: "previous-transcriber",
            translation: "previous-translator"
        )

        queue.retry(id)

        let retried = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertNil(retried.executedModels.transcription)
        XCTAssertNil(retried.executedModels.translation)

        await engine.waitForSuspendedDownloads(1)
        queue.cancel(id)
        await engine.completeNextDownload()
        try await waitForStage(.cancelled, id: id, in: queue)
    }

    func testRetryRefreshesTheFrozenSettingsSnapshotBeforeTheNewAttemptStarts() async throws {
        let engine = ControlledDownloadEngine(mode: .suspended(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        var frozen = AppSettings()
        frozen.translationTargetLanguage = "en"
        let id = queue.enqueue(
            info: makeVideoInfo(),
            request: makeRequest(),
            chineseMode: .off,
            settings: frozen,
            startImmediately: false
        )
        var refreshedInputs: [AppSettings] = []
        queue.retrySettingsRefresher = { taskSettings in
            refreshedInputs.append(taskSettings)
            var updated = taskSettings
            updated.aiModel = "configured-after-failure"
            return updated
        }
        let index = try XCTUnwrap(queue.items.firstIndex { $0.id == id })
        queue.items[index].stage = .failed("translation was not set up")

        queue.retry(id)

        XCTAssertEqual(refreshedInputs, [frozen])
        let retried = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertEqual(retried.settings.aiModel, "configured-after-failure")
        XCTAssertEqual(retried.settings.translationTargetLanguage, "en")

        await engine.waitForSuspendedDownloads(1)
        queue.cancel(id)
        await engine.completeNextDownload()
        try await waitForStage(.cancelled, id: id, in: queue)
    }

    func testRetryWithLocalASRClearsPreviousExecutedModelsBeforeNewAttemptStarts() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-local-asr-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let video = directory.appendingPathComponent("retry-local-asr.mp4")
        try Data().write(to: video)

        let queue = QueueManager(
            engine: ControlledDownloadEngine(mode: .immediate(makeDownloadResult())),
            localASRGenerator: SleepingLocalASRGenerator()
        )
        let id = queue.enqueue(
            info: makeVideoInfo(),
            request: makeRequest(),
            chineseMode: .off,
            settings: AppSettings(localASREnabled: true, localASRModelID: "fixture"),
            startImmediately: false
        )
        let index = try XCTUnwrap(queue.items.firstIndex { $0.id == id })
        queue.items[index].stage = .done
        queue.items[index].resultFiles = [video]
        queue.items[index].executedModels = LibraryActualModels(
            transcription: "previous-transcriber",
            translation: "previous-translator"
        )

        queue.retryWithLocalASR(id)

        let retried = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertNil(retried.executedModels.transcription)
        XCTAssertNil(retried.executedModels.translation)

        queue.cancel(id)
        try await waitForStage(.cancelled, id: id, in: queue)
    }

    func testStartedRunUsesItsFrozenLocalASRResourceInsteadOfMutableQueueReadiness() async throws {
        let engine = ControlledDownloadEngine(mode: .immediate(makeDownloadResult()))
        let frozenGenerator = TaggedLocalASRGenerator(tag: "frozen")
        let mutableGenerator = TaggedLocalASRGenerator(tag: "mutable")
        let queue = QueueManager(
            engine: engine,
            localASRGenerator: mutableGenerator,
            localASRRunProvider: { _ in frozenGenerator }
        )
        let localTrack = SubtitleChoice(
            languageCode: "en",
            label: "English · Local recognition",
            sourceKind: .localASR
        )
        let request = DownloadRequest(
            url: "https://example.com/frozen-local-asr",
            videoID: "queue-lifecycle-video",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [localTrack],
            primarySubtitleTrackID: localTrack.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: FileManager.default.temporaryDirectory
        )
        let id = queue.enqueue(
            info: makeVideoInfo(),
            request: request,
            chineseMode: .off,
            settings: AppSettings(localASREnabled: true, localASRModelID: "fixture"),
            startImmediately: false
        )

        XCTAssertTrue(queue.start(id: id))
        try await waitForStage(.done, id: id, in: queue)

        XCTAssertEqual(frozenGenerator.callCount, 1)
        XCTAssertEqual(mutableGenerator.callCount, 0)
        let completed = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertEqual(completed.executedModels.transcription, "fixture")
        XCTAssertTrue(completed.resultFiles.contains { $0.lastPathComponent.contains("frozen") })
    }

    func testEnqueueUsesProvidedLibraryItemAndVersionIDs() throws {
        let queue = QueueManager(engine: ControlledDownloadEngine(mode: .immediate(makeDownloadResult())))
        let libraryItemID = UUID()
        let libraryVersionID = UUID()

        let id = queue.enqueue(
            info: makeVideoInfo(),
            request: makeRequest(),
            chineseMode: .off,
            settings: AppSettings(),
            libraryItemID: libraryItemID,
            libraryVersionID: libraryVersionID,
            startImmediately: false
        )

        let queued = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertEqual(queued.libraryItemID, libraryItemID)
        XCTAssertEqual(queued.libraryVersionID, libraryVersionID)
    }

    func testStartRunsUpdatedSnapshotOnlyOnceAndRejectsFurtherUpdates() async throws {
        let engine = ControlledDownloadEngine(mode: .suspended(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let id = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(), chineseMode: .off,
            settings: AppSettings(), startImmediately: false
        )
        let snapshotRequest = makeRequest(url: "https://example.com/snapshot", formatID: "snapshot")
        let snapshotSettings = AppSettings(maxConcurrentDownloads: 1, maxConcurrentBurns: 1)
        XCTAssertTrue(queue.updateQueuedConfiguration(
            id: id, request: snapshotRequest, mode: .off, settings: snapshotSettings
        ))

        XCTAssertTrue(queue.start(id: id))
        XCTAssertFalse(queue.start(id: id))
        await engine.waitForSuspendedDownloads(1)

        let callCount = await engine.downloadCallCount
        let requests = await engine.downloadRequests
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(requests.map(\.url), ["https://example.com/snapshot"])
        XCTAssertFalse(queue.updateQueuedConfiguration(
            id: id, request: makeRequest(url: "https://example.com/ignored"),
            mode: .off, settings: AppSettings()
        ))
        let running = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertEqual(running.request.url, "https://example.com/snapshot")
        XCTAssertEqual(running.settings, snapshotSettings)

        await engine.completeNextDownload()
        try await waitForStage(.done, id: id, in: queue)
    }

    func testStartAllBeginsEachDeferredTaskOnlyOnce() async throws {
        let engine = ControlledDownloadEngine(mode: .suspended(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let first = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(url: "https://example.com/first"),
            chineseMode: .off, settings: AppSettings(), startImmediately: false
        )
        let second = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(url: "https://example.com/second"),
            chineseMode: .off, settings: AppSettings(), startImmediately: false
        )

        XCTAssertEqual(queue.startAll(), 2)
        XCTAssertEqual(queue.startAll(), 0)
        await engine.waitForSuspendedDownloads(2)
        let requests = await engine.downloadRequests
        XCTAssertEqual(Set(requests.map(\.url)), Set([
            "https://example.com/first", "https://example.com/second",
        ]))

        queue.cancel(first)
        queue.cancel(second)
        await engine.completeNextDownload()
        await engine.completeNextDownload()
        try await waitForStage(.cancelled, id: first, in: queue)
        try await waitForStage(.cancelled, id: second, in: queue)
    }

    func testCancelShowsCancellingUntilPipelineConverges() async throws {
        let engine = ControlledDownloadEngine(mode: .suspended(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let id = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(), chineseMode: .off,
            settings: AppSettings(), startImmediately: false
        )
        XCTAssertTrue(queue.start(id: id))
        await engine.waitForSuspendedDownloads(1)

        queue.cancel(id)

        let cancelling = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertTrue(cancelling.stage == QueueManager.ItemStage.cancelling)
        XCTAssertFalse(cancelling.statusText?.isEmpty ?? true)
        XCTAssertEqual(queue.openTaskCount, 1)
        XCTAssertFalse(queue.hasFinishedItems)
        XCTAssertFalse(queue.pause(id))
        queue.retry(id)
        XCTAssertTrue((try XCTUnwrap(queue.items.first { $0.id == id })).stage == QueueManager.ItemStage.cancelling)
        queue.runner.clearFinished()
        XCTAssertEqual(queue.items.count, 1)

        // The fake completes successfully after cancellation; cancellation must still win.
        await engine.completeNextDownload()
        try await waitForStage(.cancelled, id: id, in: queue)
        XCTAssertEqual(queue.openTaskCount, 0)
        XCTAssertTrue(queue.hasFinishedItems)
    }

    func testCancelUnstartedDraftSettlesWithoutStartingPipeline() async throws {
        let engine = ControlledDownloadEngine(mode: .suspended(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let id = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(), chineseMode: .off,
            settings: AppSettings(), startImmediately: false
        )

        queue.cancel(id)

        let callCount = await engine.downloadCallCount
        XCTAssertEqual(callCount, 0)
        XCTAssertTrue((try XCTUnwrap(queue.items.first { $0.id == id })).stage == QueueManager.ItemStage.cancelled)
        XCTAssertEqual(queue.openTaskCount, 0)
    }

    func testLegacyEnqueueStillStartsImmediately() async throws {
        let engine = ControlledDownloadEngine(mode: .suspended(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let id = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(), chineseMode: .off, settings: AppSettings()
        )

        await engine.waitForSuspendedDownloads(1)
        let callCount = await engine.downloadCallCount
        XCTAssertEqual(callCount, 1)

        queue.cancel(id)
        await engine.completeNextDownload()
        try await waitForStage(.cancelled, id: id, in: queue)
    }

    func testRetryAfterCancellationStartsExactlyOneFreshAttempt() async throws {
        let engine = ControlledDownloadEngine(mode: .suspended(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let id = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(), chineseMode: .off, settings: AppSettings()
        )
        await engine.waitForSuspendedDownloads(1)
        queue.cancel(id)
        await engine.completeNextDownload()
        try await waitForStage(.cancelled, id: id, in: queue)

        queue.retry(id)
        await engine.waitForSuspendedDownloads(1)
        let downloadCallCount = await engine.downloadCallCount
        XCTAssertEqual(downloadCallCount, 2)
        queue.cancel(id)
        await engine.completeNextDownload()
        try await waitForStage(.cancelled, id: id, in: queue)
    }

    /// The download is done; only the conversion has to run again.
    func testRetryAfterAFailedConversionDoesNotDownloadAgain() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-conversion-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let video = directory.appendingPathComponent("not-a-video.mp4")
        try Data("not a video".utf8).write(to: video)
        let engine = ControlledDownloadEngine(mode: .immediate(DownloadResult(files: [video])))
        let queue = QueueManager(engine: engine)
        let id = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(outputFormat: .mp4H264),
            chineseMode: .off, settings: AppSettings()
        )
        try await waitForFailure(id: id, in: queue)

        queue.retry(id)
        try await waitForFailure(id: id, in: queue)
        var downloads = await engine.downloadCallCount
        XCTAssertEqual(downloads, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))

        // Without the file there is nothing to convert, so it is fetched again.
        try FileManager.default.removeItem(at: video)
        queue.retry(id)
        try await waitForFailure(id: id, in: queue)
        downloads = await engine.downloadCallCount
        XCTAssertEqual(downloads, 2)
    }

    func testConversionRetryLeavesAFileAnotherTaskDelivered() async throws {
        let (queue, engine, id, video, directory) = try await makeFailedConversion()
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(), chineseMode: .off, settings: AppSettings()
        )
        try await waitForStage(.done, id: other, in: queue)

        queue.retry(id)
        XCTAssertEqual(queue.items.first { $0.id == id }?.skipDownloadWhenStarted, false)
        try await waitForFailure(id: id, in: queue)
        let downloads = await engine.downloadCallCount
        XCTAssertEqual(downloads, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))
    }

    func testCancellingARetryBeforeItConvertsKeepsTheDownload() async throws {
        let (queue, _, id, video, directory) = try await makeFailedConversion()
        defer { try? FileManager.default.removeItem(at: directory) }

        queue.retry(id)
        queue.cancel(id)
        try await waitForStage(.cancelled, id: id, in: queue)
        queue.retry(id)

        let retried = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertTrue(retried.skipDownloadWhenStarted)
        XCTAssertEqual(retried.resultFiles, [video])
        try await waitForFailure(id: id, in: queue)
    }

    private func makeFailedConversion() async throws
        -> (QueueManager, ControlledDownloadEngine, UUID, URL, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-conversion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let video = directory.appendingPathComponent("not-a-video.mp4")
        try Data("not a video".utf8).write(to: video)
        let engine = ControlledDownloadEngine(mode: .immediate(DownloadResult(files: [video])))
        let queue = QueueManager(engine: engine)
        let id = queue.enqueue(
            info: makeVideoInfo(), request: makeRequest(outputFormat: .mp4H264),
            chineseMode: .off, settings: AppSettings()
        )
        try await waitForFailure(id: id, in: queue)
        return (queue, engine, id, video, directory)
    }

    func testConversionOnlyRemovesAFileTheTaskDownloaded() {
        let video = URL(fileURLWithPath: "/v/a.webm")
        // A reprocess starts from an earlier version's file.
        XCTAssertFalse(QueueManager.mayRemoveConversionSource(video, initialFiles: [video], downloadedVideo: nil))
        // A fresh download, and a retry that picks that download up again.
        XCTAssertTrue(QueueManager.mayRemoveConversionSource(video, initialFiles: [], downloadedVideo: video))
        XCTAssertTrue(QueueManager.mayRemoveConversionSource(video, initialFiles: [video], downloadedVideo: video))
    }

    private func waitForFailure(id: UUID, in queue: QueueManager) async throws {
        for _ in 0..<1000 {
            if case .failed = queue.items.first(where: { $0.id == id })?.stage { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for the conversion to fail")
    }

    func testDeferredReprocessRetainsProvidedLibraryIDsUntilExplicitStart() async throws {
        let engine = ControlledDownloadEngine(mode: .suspended(makeDownloadResult()))
        let queue = QueueManager(engine: engine)
        let libraryItemID = UUID()
        let libraryVersionID = UUID()
        let id = queue.enqueueReprocess(
            info: makeVideoInfo(), request: makeRequest(), chineseMode: .off, settings: AppSettings(),
            existingFiles: [], libraryItemID: libraryItemID, libraryVersionID: libraryVersionID,
            reuseExistingArtifacts: false, startImmediately: false
        )

        let queued = try XCTUnwrap(queue.items.first { $0.id == id })
        let callsBeforeStart = await engine.downloadCallCount
        XCTAssertEqual(queued.libraryItemID, libraryItemID)
        XCTAssertEqual(queued.libraryVersionID, libraryVersionID)
        XCTAssertNil(queued.task)
        XCTAssertEqual(callsBeforeStart, 0)

        XCTAssertTrue(queue.start(id: id))
        await engine.waitForSuspendedDownloads(1)
        queue.cancel(id)
        await engine.completeNextDownload()
        try await waitForStage(.cancelled, id: id, in: queue)
    }
}

private actor ControlledDownloadEngine: DownloadEngine {
    enum Mode: Sendable {
        case immediate(DownloadResult)
        case suspended(DownloadResult)
    }

    private let mode: Mode
    private(set) var downloadCallCount = 0
    private(set) var downloadRequests: [DownloadRequest] = []
    private var pendingDownloads: [CheckedContinuation<DownloadResult, Error>] = []
    private var suspensionWaiters: [(minimum: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(mode: Mode) { self.mode = mode }

    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }

    func analyze(url: String) async throws -> VideoInfo {
        throw MoongateError.analyzeFailed("not used by queue lifecycle tests")
    }

    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        downloadCallCount += 1
        downloadRequests.append(request)
        switch mode {
        case .immediate(let result):
            return result
        case .suspended:
            return try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<DownloadResult, Error>) in
                pendingDownloads.append(continuation)
                resumeSuspensionWaiters()
            }
        }
    }

    func waitForSuspendedDownloads(_ count: Int) async {
        guard pendingDownloads.count < count else { return }
        await withCheckedContinuation { continuation in
            suspensionWaiters.append((minimum: count, continuation: continuation))
        }
    }

    func completeNextDownload() {
        guard !pendingDownloads.isEmpty else {
            preconditionFailure("Expected a suspended download")
        }
        guard case .suspended(let result) = mode else {
            preconditionFailure("Only suspended downloads can be completed manually")
        }
        pendingDownloads.removeFirst().resume(returning: result)
    }

    func fetchSubtitleText(
        url: String,
        preferredLanguages: [String],
        control: TaskControlToken?
    ) async throws -> String? { nil }

    nonisolated func invalidateInfoCache(for url: String) {}

    private func resumeSuspensionWaiters() {
        let ready = suspensionWaiters.filter { $0.minimum <= pendingDownloads.count }
        suspensionWaiters.removeAll { $0.minimum <= pendingDownloads.count }
        ready.forEach { $0.continuation.resume() }
    }
}

private final class TaggedLocalASRGenerator: LocalASRSubtitleGenerator, @unchecked Sendable {
    private let tag: String
    private let lock = NSLock()
    private var storedCallCount = 0

    init(tag: String) {
        self.tag = tag
    }

    var callCount: Int {
        lock.withLock { storedCallCount }
    }

    func generateSourceSubtitle(
        videoFile: URL,
        languageCode: String,
        promptMetadata: ASRPromptMetadata?,
        control: TaskControlToken?,
        progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> GeneratedLocalASRSource {
        lock.withLock { storedCallCount += 1 }
        let output = videoFile
            .deletingPathExtension()
            .appendingPathExtension("local-asr.\(languageCode).\(tag).srt")
        try """
        1
        00:00:00,000 --> 00:00:01,000
        \(tag)

        """.write(to: output, atomically: true, encoding: .utf8)
        progress(ASRProgress(phase: .speechRecognition, completedUnits: 1, totalUnits: 1))
        return GeneratedLocalASRSource(url: output, confidence: nil)
    }
}

private final class SleepingLocalASRGenerator: LocalASRSubtitleGenerator, @unchecked Sendable {
    func generateSourceSubtitle(
        videoFile: URL,
        languageCode: String,
        promptMetadata: ASRPromptMetadata?,
        control: TaskControlToken?,
        progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> GeneratedLocalASRSource {
        try await Task.sleep(nanoseconds: 60_000_000_000)
        throw CancellationError()
    }
}

/// Stands in for the whisper generator: re-plans an existing subtitle by writing new text.
private final class RefreshingLocalASRGenerator: LocalASRSubtitleGenerator, @unchecked Sendable {
    private let replannedText: String
    private let lock = NSLock()
    private var storedRefreshed: [URL] = []
    private var storedGenerateCallCount = 0

    init(replannedText: String) {
        self.replannedText = replannedText
    }

    var refreshedSubtitles: [URL] { lock.withLock { storedRefreshed } }
    var generateCallCount: Int { lock.withLock { storedGenerateCallCount } }

    func refreshStaleSourceSubtitle(_ subtitle: URL) -> LocalASRSourceRefreshOutcome {
        lock.withLock { storedRefreshed.append(subtitle) }
        do {
            try replannedText.write(to: subtitle, atomically: true, encoding: .utf8)
            return .refreshed
        } catch {
            return .transcriptUnavailable
        }
    }

    func generateSourceSubtitle(
        videoFile: URL,
        languageCode: String,
        promptMetadata: ASRPromptMetadata?,
        control: TaskControlToken?,
        progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> GeneratedLocalASRSource {
        lock.withLock { storedGenerateCallCount += 1 }
        throw MoongateError.cancelled
    }
}

private func healthyLocalASRSubtitle() -> String {
    let lines = [
        "The meeting starts with a short introduction from the host.",
        "Everyone shares the main thing they want to finish today.",
        "We compare the results carefully before making a decision.",
        "The next section explains how the video will be processed.",
        "Please keep the original captions when they are already available.",
        "A local transcript can be reused without downloading it again.",
        "The review finishes with a clear list of follow-up actions.",
        "We leave enough time to answer questions from the audience.",
        "The final version keeps the source file and its subtitles together.",
        "Thank you for watching and see you in the next update.",
    ]
    return lines.enumerated().map { index, text in
        let start = index * 2
        let end = start + 1
        return """
        \(index + 1)
        00:00:\(String(format: "%02d", start)),000 --> 00:00:\(String(format: "%02d", end)),500
        \(text)
        """
    }.joined(separator: "\n\n")
}

private func makeVideoInfo() -> VideoInfo {
    VideoInfo(
        sourceURL: "https://example.com/source",
        videoID: "queue-lifecycle-video",
        title: "Queue lifecycle fixture",
        durationText: nil,
        thumbnailURL: nil,
        uploader: nil,
        formats: [FormatChoice(id: "best", label: "Best")],
        subtitles: []
    )
}

private func makeRequest(
    url: String = "https://example.com/source",
    formatID: String = "best",
    outputFormat: OutputFormat = .original
) -> DownloadRequest {
    DownloadRequest(
        url: url,
        videoID: "queue-lifecycle-video",
        formatID: formatID,
        subtitleLangs: [],
        autoSubtitleLangs: [],
        destinationDirectory: FileManager.default.temporaryDirectory,
        outputFormat: outputFormat
    )
}

private func makeDownloadResult() -> DownloadResult {
    DownloadResult(files: [
        FileManager.default.temporaryDirectory.appendingPathComponent("queue-lifecycle-video.mp4")
    ])
}

@MainActor
private func waitForStage(
    _ expected: QueueManager.ItemStage,
    id: UUID,
    in queue: QueueManager
) async throws {
    for _ in 0..<100 {
        if queue.items.first(where: { $0.id == id })?.stage == expected {
            return
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for queue item to reach expected stage")
}
