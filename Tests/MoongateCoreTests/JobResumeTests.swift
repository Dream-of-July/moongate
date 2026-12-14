import Foundation
import XCTest
@testable import MoongateCore

/// Resuming a task from its job record after a force quit (M4b S5). Every stage runs on a
/// fake: nothing is downloaded, recognised, translated or encoded for real, and every file
/// lives in a temporary folder.
@MainActor
final class JobResumeTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("job-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Download

    func testAnInterruptedDownloadRunsAgainIntoTheSameFolderAndName() async throws {
        let engine = RecordingEngine(directory: directory)
        let runner = makeRunner(engine: engine)
        let part = directory.appendingPathComponent("A title [abc123].mp4.part")
        try Data("first half".utf8).write(to: part)
        let record = try makeRecord(stage: .downloading, mode: .off)

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done }

        let requests = await engine.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.destinationDirectory.standardizedFileURL, directory.standardizedFileURL)
        XCTAssertEqual(requests.first?.preferredTitle, "A title", "Same title, same yt-dlp output name")
        XCTAssertEqual(requests.first?.url, "https://www.youtube.com/watch?v=abc123")
        let partSeen = await engine.partExistedAtStart
        XCTAssertEqual(partSeen, [true], "Nothing removed the .part before yt-dlp ran again")
        XCTAssertEqual(item.id, record.id)
        XCTAssertEqual(item.libraryItemID, record.libraryItemID)
        XCTAssertEqual(item.libraryVersionID, record.libraryVersionID)
    }

    func testADownloadIsNotReplayedFromALinkThatLostPartOfItself() throws {
        let runner = makeRunner(engine: RecordingEngine(directory: directory))
        var record = try makeRecord(stage: .downloading, mode: .off)
        record.sourceURLIsReplayable = false

        XCTAssertFalse(runner.resume(record: record), "The item is marked interrupted instead")
        XCTAssertTrue(runner.items.isEmpty)
    }

    func testAPausedTaskComesBackPaused() async throws {
        let engine = RecordingEngine(directory: directory)
        let runner = makeRunner(engine: engine)
        var record = try makeRecord(stage: .downloading, mode: .off)
        record.isPaused = true

        XCTAssertTrue(runner.resume(record: record))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(runner.items.first?.isPaused, true)
        let count = await engine.requests.count
        XCTAssertEqual(count, 0, "A paused task does not download until it is resumed")
    }

    // MARK: - Conversion

    func testAConversionKeepsItsSourceAndHalfWrittenOutputIsRemoved() async throws {
        let runner = makeRunner(engine: RecordingEngine(directory: directory))
        let video = try writeVideo()
        let halfWritten = directory.appendingPathComponent("video.transcoding.ab12cd34.mp4")
        try Data("half".utf8).write(to: halfWritten)
        let unrelated = directory.appendingPathComponent("other.transcoding.ab12cd34.mp4")
        try Data("other".utf8).write(to: unrelated)
        var record = try makeRecord(stage: .downloading, mode: .off, artifacts: [video])
        record.isConversionPending = true
        record.downloadedVideo = video.path

        XCTAssertTrue(runner.resume(record: record))
        let started = try XCTUnwrap(runner.items.first)
        XCTAssertTrue(started.skipDownloadWhenStarted, "The kept source is converted, not downloaded again")
        XCTAssertTrue(started.isConversionPending)
        XCTAssertEqual(started.downloadedVideo, video, "The source may go once the conversion is done")
        _ = try await waitFor(record.id, in: runner) { $0.stage == .done }
        XCTAssertFalse(FileManager.default.fileExists(atPath: halfWritten.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path), "Only this video's leftovers go")
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))
    }

    /// A task whose playback conversion had kept the original, killed later on, still
    /// says so when it finishes after the restart.
    func testAResumedTaskStillSaysItsConversionKeptTheOriginal() async throws {
        let runner = makeRunner(engine: RecordingEngine(directory: directory))
        let video = try writeVideo()
        var record = try makeRecord(stage: .downloading, mode: .off, artifacts: [video])
        record.playbackConversionKeptOriginal = true

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done }

        let note = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
        XCTAssertEqual(item.playbackConversionNote, note)
        XCTAssertEqual(item.statusText, note)
        XCTAssertEqual(JobRecord(item: { var copy = item; copy.stage = .translating; return copy }())?
            .playbackConversionKeptOriginal, true)
    }

    /// The model behind a reused recognized subtitle survives a force quit; a record that
    /// has none writes no key, so older files and builds are unchanged.
    func testAResumedTaskKeepsTheModelOfItsInheritedSubtitle() async throws {
        let runner = makeRunner(engine: RecordingEngine(directory: directory))
        let video = try writeVideo()
        var record = try makeRecord(stage: .downloading, mode: .off, artifacts: [video])
        let plain = try XCTUnwrap(String(data: JSONEncoder().encode(record), encoding: .utf8))
        XCTAssertFalse(plain.contains("inheritedTranscriptionModel"))

        record.inheritedTranscriptionModel = "whisper.cpp:small-q5_1"
        let decoded = try JSONDecoder().decode(JobRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded.inheritedTranscriptionModel, "whisper.cpp:small-q5_1")

        XCTAssertTrue(runner.resume(record: decoded))
        let item = try XCTUnwrap(runner.items.first)
        XCTAssertEqual(item.inheritedTranscriptionModel, "whisper.cpp:small-q5_1")
        XCTAssertEqual(JobRecord(item: { var copy = item; copy.stage = .translating; return copy }())?
            .inheritedTranscriptionModel, "whisper.cpp:small-q5_1")
    }

    func testAResumedTaskWithoutTheNoteHasNone() async throws {
        let runner = makeRunner(engine: RecordingEngine(directory: directory))
        let video = try writeVideo()
        let record = try makeRecord(stage: .downloading, mode: .off, artifacts: [video])
        XCTAssertNil(record.playbackConversionKeptOriginal)

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done }
        XCTAssertNil(item.playbackConversionNote)
    }

    // MARK: - Free stages run on their own

    func testLocalRecognitionRunsAgainWhenItsSubtitleIsMissing() async throws {
        let local = FakeLocalRecognizer()
        let runner = makeRunner(engine: RecordingEngine(directory: directory), local: local)
        let video = try writeVideo()
        let record = try makeRecord(stage: .downloading, mode: .off, artifacts: [video], localTrack: true)

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done }

        XCTAssertEqual(local.callCount, 1)
        XCTAssertTrue(item.resultFiles.contains { $0.lastPathComponent.contains(".local-asr.") })
    }

    func testAppleTranslationRunsWithoutAsking() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(engine: RecordingEngine(directory: directory), translator: translator)
        let video = try writeVideo()
        let subtitle = try writeLocalSubtitle()
        var settings = AppSettings()
        settings.translationFollowsDefault = false
        settings.translationEngine = .appleTranslationLowLatency
        let record = try makeRecord(stage: .translating, mode: .srtOnly, artifacts: [video, subtitle],
                                    localTrack: true, settings: settings)

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done }

        XCTAssertEqual(translator.callCount, 1)
        XCTAssertNil(item.awaitingPaidConfirmation)
    }

    func testABurnRunsAgainWithTheTranslationAlreadyPaidFor() async throws {
        let translator = CountingTranslator()
        let burner = CountingBurner()
        let runner = makeRunner(engine: RecordingEngine(directory: directory), translator: translator, burner: burner)
        let video = try writeVideo()
        let subtitle = try writeLocalSubtitle()
        let translated = directory.appendingPathComponent("video.local-asr.en.zh.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: translated, atomically: true, encoding: .utf8)
        var record = try makeRecord(stage: .burning, mode: .burnIn, artifacts: [video, subtitle, translated], localTrack: true)
        record.translatedSubtitle = translated.path

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done }

        XCTAssertEqual(translator.callCount, 0, "A translation already paid for is not paid for again")
        XCTAssertEqual(burner.callCount, 1)
        XCTAssertEqual(burner.subtitles, [translated])
        XCTAssertFalse(item.partialFailure)
    }

    // MARK: - Paid stages wait for Continue

    func testAnLLMTranslationIsNeverCalledAgainWithoutConfirmation() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(engine: RecordingEngine(directory: directory), translator: translator)
        let video = try writeVideo()
        let subtitle = try writeLocalSubtitle()
        let record = try makeRecord(stage: .translating, mode: .srtOnly, artifacts: [video, subtitle], localTrack: true)
        XCTAssertTrue(PipelineRunner.translationCostsMoney(try XCTUnwrap(record.runSettings)))

        XCTAssertTrue(runner.resume(record: record))
        let waiting = try await waitFor(record.id, in: runner) { $0.stage.isFailed }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(translator.callCount, 0)
        XCTAssertEqual(waiting.awaitingPaidConfirmation, .translation)
        XCTAssertEqual(waiting.statusText, PipelineRunner.awaitingConfirmationReason(for: .translation))
        XCTAssertEqual(waiting.resultFiles, [video, subtitle], "The files are kept")
        XCTAssertNotNil(JobRecord(item: waiting), "It keeps its record, so it asks again after another restart")

        // Continue (the library's primary action) is the confirmation.
        XCTAssertTrue(runner.resume(record.id))
        let finished = try await waitFor(record.id, in: runner) { $0.stage == .done }
        XCTAssertEqual(translator.callCount, 1)
        XCTAssertNil(finished.awaitingPaidConfirmation)
    }

    func testRetryOnAWaitingTaskIsTheSameContinue() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(engine: RecordingEngine(directory: directory), translator: translator)
        let record = try makeRecord(stage: .translating, mode: .srtOnly,
                                    artifacts: [try writeVideo(), try writeLocalSubtitle()], localTrack: true)
        XCTAssertTrue(runner.resume(record: record))
        _ = try await waitFor(record.id, in: runner) { $0.stage.isFailed }

        runner.retry(record.id)
        _ = try await waitFor(record.id, in: runner) { $0.stage == .done }
        XCTAssertEqual(translator.callCount, 1)
    }

    func testATaskThatWasWaitingAsksAgainAndRunsNothing() async throws {
        let translator = CountingTranslator()
        let engine = RecordingEngine(directory: directory)
        let runner = makeRunner(engine: engine, translator: translator)
        var record = try makeRecord(stage: .awaitingConfirmation, mode: .srtOnly,
                                    artifacts: [try writeVideo(), try writeLocalSubtitle()], localTrack: true)
        record.awaitingConfirmation = .translation

        XCTAssertTrue(runner.resume(record: record))
        let item = try XCTUnwrap(runner.items.first)
        XCTAssertEqual(item.awaitingPaidConfirmation, .translation)
        XCTAssertTrue(item.stage.isFailed)
        XCTAssertNil(item.task)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(translator.callCount, 0)
        let downloads = await engine.requests.count
        XCTAssertEqual(downloads, 0)
    }

    func testCloudRecognitionWaitsForContinueAndThenRunsOnce() async throws {
        let cloud = FakeCloudRecognizer(directory: directory)
        let runner = makeRunner(engine: RecordingEngine(directory: directory), cloud: cloud)
        let video = try writeVideo()
        // Killed while cloud recognition ran.
        let record = try makeRecord(stage: .downloading, mode: .off, artifacts: [video], policy: .cloudASR,
                                    paidStarted: [.cloudRecognition])

        XCTAssertTrue(runner.resume(record: record))
        let waiting = try await waitFor(record.id, in: runner) { $0.stage.isFailed }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(cloud.callCount, 0, "Cloud recognition is never re-run on its own")
        XCTAssertEqual(waiting.awaitingPaidConfirmation, .cloudRecognition)

        XCTAssertTrue(runner.resume(record.id))
        let finished = try await waitFor(record.id, in: runner) { $0.stage == .done }
        XCTAssertEqual(cloud.callCount, 1)
        XCTAssertEqual(finished.cloudRecognitionSubtitle, cloud.output)
    }

    func testCloudRecognitionAlreadyPaidForIsReused() async throws {
        let cloud = FakeCloudRecognizer(directory: directory)
        let runner = makeRunner(engine: RecordingEngine(directory: directory), cloud: cloud)
        let video = try writeVideo()
        let recognized = directory.appendingPathComponent("video.cloud-asr.en.srt")
        try englishSubtitle().write(to: recognized, atomically: true, encoding: .utf8)
        var record = try makeRecord(stage: .downloading, mode: .off, artifacts: [video, recognized], policy: .cloudASR)
        record.cloudRecognitionSubtitle = recognized.path

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done }
        XCTAssertEqual(cloud.callCount, 0)
        XCTAssertTrue(item.resultFiles.contains(recognized))
    }

    func testAPaidStageThatNeverStartedRunsOnTheConsentFromTheStart() async throws {
        let translator = CountingTranslator()
        let engine = RecordingEngine(directory: directory)
        let runner = makeRunner(engine: engine, translator: translator, local: FakeLocalRecognizer())
        // Killed mid-download; the LLM translation had not started.
        let record = try makeRecord(stage: .downloading, mode: .srtOnly, localTrack: true)
        XCTAssertEqual(record.paidStagesStarted, [])
        XCTAssertTrue(PipelineRunner.translationCostsMoney(try XCTUnwrap(record.runSettings)))

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertNil(item.awaitingPaidConfirmation, "Nothing was paid yet, so there is nothing to confirm")
        XCTAssertEqual(translator.callCount, 1)
        let downloads = await engine.requests.count
        XCTAssertEqual(downloads, 1)
    }

    func testACloudRecognitionThatNeverStartedRunsOnItsOwn() async throws {
        let cloud = FakeCloudRecognizer(directory: directory)
        let runner = makeRunner(engine: RecordingEngine(directory: directory), cloud: cloud)
        let record = try makeRecord(stage: .downloading, mode: .off, policy: .cloudASR)

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }
        XCTAssertEqual(item.stage, .done)
        XCTAssertEqual(cloud.callCount, 1)
    }

    func testATranslationThatRanBeforeButLostItsFileAsksAgain() async throws {
        let translator = CountingTranslator()
        let burner = CountingBurner()
        let runner = makeRunner(engine: RecordingEngine(directory: directory), translator: translator, burner: burner)
        let video = try writeVideo()
        let subtitle = try writeLocalSubtitle()
        // Killed while burning; the paid translation it had is gone from the folder.
        var record = try makeRecord(stage: .burning, mode: .burnIn, artifacts: [video, subtitle], localTrack: true,
                                    paidStarted: [.translation])
        record.translatedSubtitle = directory.appendingPathComponent("video.local-asr.en.zh.srt").path

        XCTAssertTrue(runner.resume(record: record))
        let waiting = try await waitFor(record.id, in: runner) { $0.stage.isFailed || $0.stage == .done }
        XCTAssertEqual(waiting.awaitingPaidConfirmation, .translation)
        XCTAssertEqual(translator.callCount, 0)
        XCTAssertEqual(burner.callCount, 0)
    }

    /// The record on disk says a paid stage started before its service is called, so a
    /// force quit at any moment after that leaves a record that asks first.
    func testAPaidStageIsNotedOnDiskBeforeTheServiceIsCalled() async throws {
        let store = JobStore(directory: directory)
        let translator = CountingTranslator()
        translator.onCall = {
            guard let data = try? Data(contentsOf: store.fileURL),
                  let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let jobs = top["jobs"] as? [[String: Any]] else { return false }
            return jobs.contains { ($0["paidStagesStarted"] as? [String])?.contains("translation") == true }
        }
        let runner = makeRunner(engine: RecordingEngine(directory: directory), translator: translator,
                                local: FakeLocalRecognizer())
        runner.jobRecorder = PipelineJobRecorder(store: store, debounceSeconds: 60)
        let record = try makeRecord(stage: .downloading, mode: .srtOnly, localTrack: true)

        XCTAssertTrue(runner.resume(record: record))
        _ = try await waitFor(record.id, in: runner) { $0.stage == .done }
        XCTAssertEqual(translator.observations, [true], "jobs.json named the translation when it was called")
    }

    // MARK: - Writer lock

    func testAnOrphanedWriterIsStoppedBeforeTheResumedRunStartsItsOwn() async throws {
        // Ignores the interrupt, like a writer busy cleaning up: only the kill ends it.
        let orphan = Process()
        orphan.executableURL = URL(fileURLWithPath: "/bin/sh")
        orphan.arguments = ["-c", "trap '' INT; while true; do sleep 1; done"]
        try orphan.run()
        defer { if orphan.isRunning { orphan.terminate() } }
        try await Task.sleep(nanoseconds: 150_000_000)
        let writer = try XCTUnwrap(ProcessIdentity.current(pid: orphan.processIdentifier))
        let lock = JobWriterLock(owner: ProcessIdentity(pid: 1, startTime: 0, executablePath: "/gone"), writer: writer)
        XCTAssertTrue(lock.hasOrphanedWriter)
        XCTAssertFalse(lock.ownerIsAnotherRunningApp)

        let engine = RecordingEngine(directory: directory)
        let runner = makeRunner(engine: engine)
        runner.orphanedWriterPollNanoseconds = 20_000_000
        runner.orphanedWriterKillAfterNanoseconds = 800_000_000
        let record = try makeRecord(stage: .downloading, mode: .off)

        XCTAssertTrue(runner.resume(record: record, writerLock: lock))
        try await Task.sleep(nanoseconds: 300_000_000)
        var downloads = await engine.requests.count
        XCTAssertEqual(downloads, 0, "No second writer while the old one runs")
        XCTAssertNotNil(runner.items.first?.statusText, "The waiting line shows")

        _ = try await waitFor(record.id, in: runner) { $0.stage == .done }
        XCTAssertFalse(writer.isRunning, "The orphan was ended, not waited for")
        downloads = await engine.requests.count
        XCTAssertEqual(downloads, 1)
    }

    /// A paused task's processes are stopped (SIGSTOP). After a force quit nobody would
    /// ever continue them, so waiting for them would wait for good.
    func testAPausedOrphanIsContinuedAndStoppedSoTheTaskCanRun() async throws {
        let orphan = try startSleeper()
        defer { if orphan.isRunning { orphan.terminate() } }
        kill(orphan.processIdentifier, SIGSTOP)
        let writer = try XCTUnwrap(ProcessIdentity.current(pid: orphan.processIdentifier))
        let lock = JobWriterLock(owner: ProcessIdentity(pid: 1, startTime: 0, executablePath: "/gone"), writer: writer)

        let engine = RecordingEngine(directory: directory)
        let runner = makeRunner(engine: engine)
        runner.orphanedWriterPollNanoseconds = 20_000_000
        var record = try makeRecord(stage: .downloading, mode: .off)
        record.isPaused = true

        XCTAssertTrue(runner.resume(record: record, writerLock: lock))
        XCTAssertEqual(runner.items.first?.isPaused, true, "It comes back paused")
        XCTAssertTrue(runner.resume(record.id), "The person resumes it")
        _ = try await waitFor(record.id, in: runner, timeout: 8) { $0.stage == .done }
        XCTAssertFalse(writer.isRunning)
        let downloads = await engine.requests.count
        XCTAssertEqual(downloads, 1)
    }

    func testAJobAnotherRunningCopyOfTheAppOwnsIsLeftAlone() throws {
        let other = try startSleeper()
        defer { other.terminate() }
        let identity = try XCTUnwrap(ProcessIdentity.current(pid: other.processIdentifier))
        let lock = JobWriterLock(owner: identity, writer: identity)
        XCTAssertTrue(lock.ownerIsAnotherRunningApp)

        let runner = makeRunner(engine: RecordingEngine(directory: directory))
        XCTAssertFalse(runner.resume(record: try makeRecord(stage: .downloading, mode: .off), writerLock: lock))
    }

    func testAReusedPidIsNotMistakenForTheOldWriter() throws {
        let sleeper = try startSleeper()
        defer { sleeper.terminate() }
        var identity = try XCTUnwrap(ProcessIdentity.current(pid: sleeper.processIdentifier))
        XCTAssertTrue(identity.isRunning)
        identity.startTime += 1
        XCTAssertFalse(identity.isRunning, "Same pid, another start time: another process")
        let mine = try XCTUnwrap(ProcessIdentity.currentProcess)
        XCTAssertFalse(JobWriterLock(owner: mine, writer: mine).hasOrphanedWriter, "This process is not an orphan")
    }

    func testTheRecorderNotesTheWriterOfAJob() async throws {
        let sleeper = try startSleeper()
        defer { sleeper.terminate() }
        let store = JobStore(directory: directory)
        let recorder = PipelineJobRecorder(store: store, debounceSeconds: 60)
        let record = try makeRecord(stage: .downloading, mode: .off)
        let runner = makeRunner(engine: RecordingEngine(directory: directory, holdsUntilCancelled: true))
        runner.jobRecorder = recorder
        XCTAssertTrue(runner.resume(record: record))
        let control = try XCTUnwrap(runner.items.first?.control)
        control.setActivePID(sleeper.processIdentifier)
        runner.items[0].statusText = "tick"
        await recorder.flush()

        let lock = await store.readLock(for: record.id)
        XCTAssertEqual(lock?.writer.pid, sleeper.processIdentifier)
        XCTAssertEqual(lock?.owner, ProcessIdentity.currentProcess)
        control.setActivePID(0)
        runner.cancel(record.id)
    }

    // MARK: - Launch: which items resume

    func testAnUndecodableRecordFallsBackToInterrupted() async throws {
        let library = LibraryStore(directory: directory)
        let broken = makeLibraryItem(state: .downloading)
        let healthy = makeLibraryItem(state: .downloading)
        try await library.save(LibraryEnvelope(items: [broken, healthy]))

        let jobs = JobStore(directory: directory)
        var good = try makeRecord(stage: .downloading, mode: .off)
        good.libraryItemID = healthy.id
        good.libraryVersionID = try XCTUnwrap(healthy.latestVersion?.id)
        try await jobs.replaceAll([good])
        let brokenJobID = UUID()
        var top = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: jobs.fileURL)) as? [String: Any])
        var entries = try XCTUnwrap(top["jobs"] as? [[String: Any]])
        entries.append(["id": brokenJobID.uuidString, "libraryItemID": broken.id.uuidString, "stage": 42])
        top["jobs"] = entries
        try JSONSerialization.data(withJSONObject: top).write(to: jobs.fileURL)

        let snapshot = await jobs.load()
        XCTAssertEqual(snapshot.undecodableJobIDs, [brokenJobID])
        let selected = JobResumeSelection.resumable(snapshot.records, in: try await library.load())
        XCTAssertEqual(selected.map(\.id), [good.id])
        _ = try await library.markActiveItemsInterrupted(excludingVersionIDs: Set(selected.map(\.libraryVersionID)))

        let loaded = try await library.load()
        XCTAssertEqual(loaded.items.first { $0.id == broken.id }?.latestVersion?.processing.state, .interrupted)
        XCTAssertEqual(loaded.items.first { $0.id == healthy.id }?.latestVersion?.processing.state, .downloading)
    }

    func testASecondCopyOfTheAppNeitherResumesNorRecords() async throws {
        let owner = JobStore(directory: directory)
        let ownerClaimed = await owner.claimOwnership()
        XCTAssertTrue(ownerClaimed)
        // Waiting for a download slot: no child process, so no writer lock either.
        let item = makeLibraryItem(state: .downloading)
        var record = try makeRecord(stage: .queued, mode: .off)
        record.libraryItemID = item.id
        record.libraryVersionID = try XCTUnwrap(item.latestVersion?.id)
        try await owner.replaceAll([record])
        let before = try Data(contentsOf: owner.fileURL)

        let library = LibraryStore(directory: directory)
        try await library.save(LibraryEnvelope(items: [item]))

        let second = JobStore(directory: directory)
        let engine = RecordingEngine(directory: directory)
        let runner = makeRunner(engine: engine)
        let recorder = PipelineJobRecorder(store: second, debounceSeconds: 0, startsRecording: false)
        runner.jobRecorder = recorder

        let outcome = await LastRunJobs.resume(jobStore: second, loadLibrary: { try await library.load() }, runner: runner)
        XCTAssertEqual(outcome, .ownedByAnotherCopy)
        XCTAssertTrue(runner.items.isEmpty, "The job runs in the other copy only")
        XCTAssertFalse(recorder.isRecording)
        recorder.discardForGracefulQuit()
        XCTAssertEqual(try Data(contentsOf: owner.fileURL), before, "The other copy's records are left alone")
        let downloads = await engine.requests.count
        XCTAssertEqual(downloads, 0)
        await owner.releaseOwnership()
    }

    func testRecordsSurviveALaunchWhereTheLibraryCannotBeOpened() async throws {
        let jobs = JobStore(directory: directory)
        let item = makeLibraryItem(state: .downloading)
        var record = try makeRecord(stage: .downloading, mode: .off)
        record.libraryItemID = item.id
        record.libraryVersionID = try XCTUnwrap(item.latestVersion?.id)
        try await jobs.replaceAll([record])
        let runner = makeRunner(engine: RecordingEngine(directory: directory, holdsUntilCancelled: true))
        let recorder = PipelineJobRecorder(store: jobs, debounceSeconds: 0, startsRecording: false)
        runner.jobRecorder = recorder

        let failed = await LastRunJobs.resume(
            jobStore: jobs,
            loadLibrary: { throw LibraryStoreError.unsupportedSchemaVersion(99) },
            runner: runner
        )
        XCTAssertEqual(failed, .libraryUnavailable)
        XCTAssertFalse(recorder.isRecording, "Nothing is written over the records")
        var snapshot = await jobs.load()
        XCTAssertEqual(snapshot.records.map(\.id), [record.id])

        // The library opens on the next try: the task resumes then.
        let envelope = LibraryEnvelope(items: [item])
        let opened = await LastRunJobs.resume(jobStore: jobs, loadLibrary: { envelope }, runner: runner)
        XCTAssertEqual(opened, .resumed([record.libraryVersionID]))
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(runner.items.map(\.id), [record.id])
        await recorder.flush()
        snapshot = await jobs.load()
        XCTAssertEqual(snapshot.records.map(\.id), [record.id])
        runner.cancel(record.id)
        await jobs.releaseOwnership()
    }

    func testOnlyTheLatestActiveVersionIsResumed() throws {
        let running = makeLibraryItem(state: .downloading)
        let finished = makeLibraryItem(state: .completed)
        let waiting = makeLibraryItem(state: .failed)
        let failed = makeLibraryItem(state: .failed)
        func record(for item: MoongateCore.LibraryItem, stage: JobRecord.Stage) throws -> JobRecord {
            var record = try makeRecord(stage: .downloading, mode: .off)
            record.libraryItemID = item.id
            record.libraryVersionID = try XCTUnwrap(item.latestVersion?.id)
            record.stage = stage
            if stage == .awaitingConfirmation { record.awaitingConfirmation = .translation }
            return record
        }
        var stale = try record(for: running, stage: .downloading)
        stale.libraryVersionID = UUID()
        let records = [
            try record(for: running, stage: .downloading),
            try record(for: finished, stage: .downloading),
            try record(for: waiting, stage: .awaitingConfirmation),
            try record(for: failed, stage: .translating),
            stale,
        ]
        let envelope = LibraryEnvelope(items: [running, finished, waiting, failed])
        let selected = JobResumeSelection.resumable(records, in: envelope)
        XCTAssertEqual(selected.map(\.libraryItemID), [running.id, waiting.id])
    }

    // MARK: - Fixtures

    private func makeRunner(
        engine: any DownloadEngine,
        translator: CountingTranslator = CountingTranslator(),
        burner: CountingBurner = CountingBurner(),
        local: FakeLocalRecognizer? = nil,
        cloud: FakeCloudRecognizer? = nil
    ) -> PipelineRunner {
        let runner = PipelineRunner(
            engine: engine,
            localASRGenerator: local,
            cloudASRGenerator: cloud,
            makeTranslator: { _ in translator },
            makeBurner: { burner },
            needsHEVCRelabel: { _ in false }
        )
        runner.availableCapacity = { _ in nil }
        return runner
    }

    private func writeVideo() throws -> URL {
        let video = directory.appendingPathComponent("video.mp4")
        try Data("video".utf8).write(to: video)
        return video
    }

    private func writeLocalSubtitle() throws -> URL {
        let subtitle = directory.appendingPathComponent("video.local-asr.en.srt")
        try englishSubtitle().write(to: subtitle, atomically: true, encoding: .utf8)
        return subtitle
    }

    private func makeRecord(
        stage: JobRecord.Stage,
        mode: ChineseSubtitleMode,
        artifacts: [URL] = [],
        localTrack: Bool = false,
        policy: SubtitleSourcePolicy? = nil,
        settings: AppSettings = AppSettings(),
        paidStarted: [JobRecord.PaidStage]? = nil
    ) throws -> JobRecord {
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        let request = DownloadRequest(
            url: "https://www.youtube.com/watch?v=abc123",
            videoID: "abc123",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: localTrack ? [track] : [],
            primarySubtitleTrackID: localTrack ? track.id : nil,
            preferredSubtitleLanguageCode: localTrack ? "en" : nil,
            subtitleSourcePolicy: policy ?? (localTrack ? .forceLocalASR : .autoBest),
            destinationDirectory: directory,
            preferredTitle: "A title"
        )
        let info = VideoInfo(
            sourceURL: request.url, videoID: "abc123", title: "A title", durationText: "0:20",
            thumbnailURL: nil, uploader: nil,
            formats: [FormatChoice(id: "best", label: "Best", estimatedBytes: 1_000)], subtitles: []
        )
        var item = PipelineItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: info.title,
            thumbnailURL: nil,
            info: info,
            request: request,
            chineseMode: mode,
            settings: settings,
            stage: .downloading,
            progress: nil,
            overallProgress: nil,
            speedText: nil,
            remainingSeconds: nil,
            progressPhase: nil,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false),
            workPlan: TaskWorkPlan(queuePlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false)),
            statusText: nil,
            resultFiles: artifacts,
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
        item.downloadedVideo = artifacts.first { PipelineRunner.videoExtensions.contains($0.pathExtension) }
        var record = try XCTUnwrap(JobRecord(item: item))
        record.stage = stage
        // What the recorder notes for a task killed in that stage (see `JobRecord.init`).
        record.paidStagesStarted = paidStarted ?? (stage == .translating ? [.translation] : [])
        return record
    }

    private func makeLibraryItem(state: LibraryItemState) -> MoongateCore.LibraryItem {
        let processing = ProcessingSummary(
            state: state,
            stage: state == .completed ? .complete : .download,
            progress: 0.5,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        return LibraryItem(
            title: "Video",
            versions: [LibraryVersion(number: 1, processing: processing, createdAt: Date(timeIntervalSince1970: 100))],
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 100)
        )
    }

    private func startSleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return process
    }

    @discardableResult
    private func waitFor(
        _ id: UUID,
        in runner: PipelineRunner,
        timeout: TimeInterval = 10,
        _ condition: (PipelineItem) -> Bool
    ) async throws -> PipelineItem {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = runner.items.first(where: { $0.id == id }), condition(item) { return item }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let item = runner.items.first { $0.id == id }
        XCTFail("Timed out; stage \(String(describing: item?.stage)), status \(String(describing: item?.statusText))")
        throw CancellationError()
    }
}

// MARK: - Fakes

/// Counts downloads and writes the finished file yt-dlp would have produced.
private actor RecordingEngine: DownloadEngine {
    private let directory: URL
    private let holdsUntilCancelled: Bool
    private(set) var requests: [DownloadRequest] = []
    private(set) var partExistedAtStart: [Bool] = []

    init(directory: URL, holdsUntilCancelled: Bool = false) {
        self.directory = directory
        self.holdsUntilCancelled = holdsUntilCancelled
    }

    nonisolated func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    nonisolated func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }

    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        requests.append(request)
        let output = request.destinationDirectory.appendingPathComponent("A title [abc123].mp4")
        partExistedAtStart.append(FileManager.default.fileExists(atPath: output.path + ".part"))
        if holdsUntilCancelled {
            while !(control?.isCancelled ?? true) { try await Task.sleep(nanoseconds: 10_000_000) }
            throw MoongateError.cancelled
        }
        try? FileManager.default.removeItem(atPath: output.path + ".part")
        try Data("video".utf8).write(to: output)
        return DownloadResult(files: [output])
    }

    nonisolated func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    nonisolated func invalidateInfoCache(for url: String) {}
}

/// A paid LLM translator in the tests: it only counts.
private final class CountingTranslator: SubtitleTranslator, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var seen: [Bool] = []
    var callCount: Int { lock.withLock { calls } }
    /// Looked at once per call, before the fake "pays".
    var onCall: (@Sendable () -> Bool)?
    var observations: [Bool] { lock.withLock { seen } }

    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let observed = onCall?()
        lock.withLock {
            calls += 1
            if let observed { seen.append(observed) }
        }
        let output = srtFile.deletingPathExtension().appendingPathExtension("zh.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: output, atomically: true, encoding: .utf8)
        progress(1)
        return output
    }
}

private final class CountingBurner: SubtitleBurner, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var burnedSubtitles: [URL] = []
    var callCount: Int { lock.withLock { calls } }
    var subtitles: [URL] { lock.withLock { burnedSubtitles } }

    func burn(
        video: URL,
        subtitle: URL,
        maxHeight: Int?,
        backend: EncodeBackend,
        alwaysH264: Bool,
        control: TaskControlToken?,
        outputTag: String?,
        subtitleFontScale: Double,
        subtitleAlignment: Int,
        subtitleColorBGRHex: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        lock.withLock {
            calls += 1
            burnedSubtitles.append(subtitle)
        }
        let output = video.deletingPathExtension().appendingPathExtension("burned.mp4")
        try Data().write(to: output)
        progress(1)
        return output
    }
}

private final class FakeLocalRecognizer: LocalASRSubtitleGenerator, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var callCount: Int { lock.withLock { calls } }

    func generateSourceSubtitle(
        videoFile: URL,
        languageCode: String,
        promptMetadata: ASRPromptMetadata?,
        control: TaskControlToken?,
        progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> GeneratedLocalASRSource {
        lock.withLock { calls += 1 }
        let output = videoFile.deletingPathExtension().appendingPathExtension("local-asr.en.srt")
        try englishSubtitle().write(to: output, atomically: true, encoding: .utf8)
        return GeneratedLocalASRSource(url: output, confidence: nil)
    }
}

/// A paid cloud recogniser in the tests: it only counts.
private final class FakeCloudRecognizer: CloudASRSubtitleGenerator, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    let output: URL
    var callCount: Int { lock.withLock { calls } }

    init(directory: URL) {
        output = directory.appendingPathComponent("video.cloud-asr.en.srt")
    }

    func generateSourceSubtitle(
        videoFile: URL,
        languageCode: String,
        promptMetadata: ASRPromptMetadata?,
        control: TaskControlToken?
    ) async throws -> GeneratedCloudASRSource {
        lock.withLock { calls += 1 }
        try englishSubtitle().write(to: output, atomically: true, encoding: .utf8)
        return GeneratedCloudASRSource(url: output)
    }
}

private func englishSubtitle() -> String {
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
        return """
        \(index + 1)
        00:00:\(String(format: "%02d", start)),000 --> 00:00:\(String(format: "%02d", start + 1)),500
        \(text)
        """
    }.joined(separator: "\n\n")
}
