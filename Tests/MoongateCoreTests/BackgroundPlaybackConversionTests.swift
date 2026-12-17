import Foundation
import MoongateMobileCore
import XCTest
@testable import Moongate
@testable import MoongateCore

/// The 2K/4K playback conversion runs behind the subtitle steps (owner's decision
/// 2026-12-14): recognising, translating and annotating start right after the download,
/// the on-screen text and the burn wait for the conversion, and every end of the task
/// waits for it too. Every stage here is a fake that waits on a latch the test opens, so
/// the order is fixed by the test, not by timing.
@MainActor
final class BackgroundPlaybackConversionTests: XCTestCase {
    private static let automatic = "best[hevc,h264]"
    private var folder: URL!
    private var watcher = BGItemWatcher()

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-bg-conversion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        watcher = BGItemWatcher()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Order

    func testTranslationStartsBeforeTheConversionFinishes() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        let translationStarted = expectation(description: "translation started")
        translator.onStart = { [converter] in
            XCTAssertFalse(converter.release.isOpen, "The conversion has not finished when translating starts")
            translationStarted.fulfill()
        }
        let runner = makeRunner(converter: converter, translator: translator)
        let id = enqueue(in: runner, mode: .srtOnly)

        await fulfillment(of: [translationStarted], timeout: 10)
        let translating = try XCTUnwrap(runner.items.first { $0.id == id })
        XCTAssertTrue(translating.isConversionPending)
        XCTAssertNotNil(translating.backgroundConversionProgress, "The conversion runs behind the translation")
        XCTAssertEqual(converter.inputs.map(\.lastPathComponent), ["video.webm"])
        let details = LibraryWorkspaceModel.liveDetails(for: translating)
        XCTAssertNotNil(details.backgroundConversionFraction)
        XCTAssertTrue(
            LibraryDisplay.liveDetail(details, localizer: Localizer(language: .zhHans)).contains("转换格式"),
            "The card says the conversion is still running"
        )

        converter.release.open()
        let done = try await until(id, in: runner) { $0.stage == .done }
        XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.mp4", "video.en.srt", "video.en.zh.srt"])
        XCTAssertEqual(done.downloadedVideo?.lastPathComponent, "video.mp4")
        XCTAssertFalse(done.isConversionPending)
        XCTAssertNil(done.backgroundConversionProgress)
        XCTAssertNil(done.conversionOutput)
        XCTAssertEqual(done.overallProgress, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("video.webm").path))
        assertEveryResultFileExists(done)
    }

    /// While translating, the task's overall progress counts the conversion behind it,
    /// and never goes back.
    func testOverallProgressCountsTheConversionBehindTheStepInFront() async throws {
        let converter = BGConverter()
        converter.firstProgress = 0.5
        let translator = BGTranslator()
        translator.holds = true
        let started = expectation(description: "translation started")
        translator.onStart = { started.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator)
        let id = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [started], timeout: 10)
        let item = try await until(id, in: runner) { $0.backgroundConversionProgress == 0.5 && $0.progressPhase == .translate }

        let plan = item.workPlan
        XCTAssertTrue(plan.phases.contains { $0.phase == .transcode })
        let withoutConversion = try XCTUnwrap(QueueProgressEstimator.taskOverallProgress(
            workPlan: plan, currentPhase: .translate, phaseProgress: item.progress, previousOverallProgress: nil
        ))
        let units = try XCTUnwrap(plan.phases.first { $0.phase == .transcode }?.units)
        let expected = withoutConversion - 0.5 * units / plan.totalUnits
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(item.overallProgress), expected - 0.0001)

        converter.release.open()
        translator.release.open()
        translator.finish.open()
        _ = try await until(id, in: runner) { $0.stage == .done }
    }

    /// Finished behind the translation and not taken yet: the progress still counts it,
    /// and the card no longer says it is converting.
    func testAConversionThatFinishedBehindTheTranslationLeavesTheCard() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        translator.holds = true
        let started = expectation(description: "translation started")
        translator.onStart = { started.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator)
        let id = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [started], timeout: 10)

        converter.release.open()
        let finished = try await until(id, in: runner) { $0.conversionOutput != nil && $0.progressPhase == .translate }
        XCTAssertEqual(finished.backgroundConversionProgress, 1)
        let details = LibraryWorkspaceModel.liveDetails(for: finished)
        XCTAssertNil(details.backgroundConversionFraction)
        XCTAssertFalse(LibraryDisplay.liveDetail(details, localizer: Localizer(language: .zhHans)).contains("转换格式"))

        translator.release.open()
        translator.finish.open()
        let done = try await until(id, in: runner) { $0.stage == .done }
        XCTAssertEqual(done.downloadedVideo?.lastPathComponent, "video.mp4")
    }

    func testTheBurnAndTheScreenTextWaitForTheConversion() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        let burner = BGBurner()
        let screen = ScreenTextCalls()
        let runner = makeRunner(converter: converter, translator: translator, burner: burner)
        runner.screenTextStage = ScreenTextStage(
            recognise: { video, _, _, _ in
                screen.record(video)
                throw ScreenTextRecognitionError.cannotReadFrames(nil)
            },
            cachedRecognition: { _, _ in nil },
            sender: { _, _, _, _ in throw MoongateError.translateFailed("not used") }
        )
        var settings = GlossFixtures.settings()
        settings.screenTextEnabled = true
        let id = enqueue(in: runner, mode: .burnIn, settings: settings)

        // Translated, then waiting for the conversion in front: nothing read the picture.
        let waiting = try await until(id, in: runner) {
            $0.translatedSubtitle != nil && $0.progressPhase == .transcode && $0.postDownloadProcessingKind == .transcoding
        }
        XCTAssertEqual(waiting.stage, .downloading)
        XCTAssertNil(waiting.backgroundConversionProgress, "The conversion is in front now")
        XCTAssertTrue(screen.videos.isEmpty)
        XCTAssertTrue(burner.videos.isEmpty)
        XCTAssertEqual(translator.calls, 1)

        converter.release.open()
        let done = try await until(id, in: runner) { $0.stage == .done }
        XCTAssertEqual(screen.videos.map(\.lastPathComponent), ["video.mp4"], "The picture is read from the converted file")
        XCTAssertEqual(burner.videos.map(\.lastPathComponent), ["video.mp4"], "The burn uses the converted file")
        XCTAssertEqual(done.resultFiles.first?.lastPathComponent, "video.burned.mp4")
        XCTAssertTrue(done.resultFiles.contains { $0.lastPathComponent == "video.mp4" })
        XCTAssertFalse(done.resultFiles.contains { $0.lastPathComponent == "video.webm" })
        assertEveryResultFileExists(done)
    }

    /// While recognising, the conversion may replace an MP4 in place (same name). The
    /// recognition goes on with what it opened, and the task ends with the H.265 file.
    func testAnInPlaceConversionWhileRecognitionReadsKeepsTheName() async throws {
        let converter = BGConverter()
        converter.output = .samePath
        let local = BGLocalRecognizer()
        local.holds = true
        let recognising = expectation(description: "recognising")
        local.onStart = { recognising.fulfill() }
        let runner = makeRunner(converter: converter, translator: BGTranslator(), local: local)
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        let request = makeRequest(
            videoID: "video", tracks: [track], primary: track.id, policy: .forceLocalASR
        )
        let id = runner.enqueue(info: info(for: request), request: request, chineseMode: .srtOnly, settings: AppSettings())
        engine(of: runner).plan(videoID: "video", files: [("video.mp4", "original")])

        await fulfillment(of: [recognising], timeout: 10)
        converter.release.open()
        _ = try await until(id, in: runner) { $0.conversionOutput != nil }
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("video.mp4"), encoding: .utf8), "hevc")
        local.release.open()

        let done = try await until(id, in: runner) { $0.stage == .done }
        XCTAssertEqual(local.seenContents, ["original"], "Recognition started on the original")
        XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.mp4", "video.local-asr.en.srt", "video.local-asr.en.zh.srt"])
        XCTAssertFalse(done.isConversionPending)
        assertEveryResultFileExists(done)
    }

    // MARK: - Same results as converting first

    func testResultsMatchConvertingFirstInEveryMode() async throws {
        for mode in [ChineseSubtitleMode.off, .srtOnly, .burnIn, .burnOriginal] {
            for releasesLate in [false, true] {
                let background = try await runToTheEnd(mode: mode, sequential: false, releasesLate: releasesLate)
                let sequential = try await runToTheEnd(mode: mode, sequential: true, releasesLate: releasesLate)
                let label = "\(mode) late=\(releasesLate)"
                XCTAssertEqual(background.stage, sequential.stage, label)
                XCTAssertEqual(background.files, sequential.files, label)
                XCTAssertEqual(background.downloadedVideo, sequential.downloadedVideo, label)
                XCTAssertEqual(background.statusText, sequential.statusText, label)
                XCTAssertEqual(background.note, sequential.note, label)
                XCTAssertEqual(background.isConversionPending, sequential.isConversionPending, label)
                XCTAssertEqual(background.partialFailure, sequential.partialFailure, label)
                XCTAssertTrue(background.allFilesExist, label)
                XCTAssertTrue(sequential.allFilesExist, label)
            }
        }
    }

    func testAFailedConversionMatchesConvertingFirst() async throws {
        for mode in [ChineseSubtitleMode.off, .srtOnly, .burnIn] {
            let background = try await runToTheEnd(mode: mode, sequential: false, releasesLate: true, fails: true)
            let sequential = try await runToTheEnd(mode: mode, sequential: true, releasesLate: true, fails: true)
            XCTAssertEqual(background.files, sequential.files, "\(mode)")
            XCTAssertEqual(background.statusText, sequential.statusText, "\(mode)")
            XCTAssertEqual(background.note, CoreL10n.t(L.Queue.playbackConversionKeptOriginal), "\(mode)")
            XCTAssertEqual(background.note, sequential.note, "\(mode)")
            XCTAssertFalse(background.isConversionPending)
            XCTAssertTrue(background.allFilesExist, "\(mode)")
        }
    }

    /// When the run can use cloud recognition (which uploads the video file), the
    /// conversion stays in front, as before.
    func testWithCloudRecognitionAvailableTheConversionStaysInFront() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        let started = expectation(description: "conversion started")
        converter.onStart = { _, _ in started.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator, cloud: BGCloudRecognizer())
        let id = enqueue(in: runner, mode: .srtOnly)

        await fulfillment(of: [started], timeout: 10)
        let converting = try await until(id, in: runner) { $0.progressPhase == .transcode }
        XCTAssertEqual(converting.postDownloadProcessingKind, .transcoding)
        XCTAssertNil(converting.backgroundConversionProgress)
        XCTAssertEqual(translator.calls, 0, "Nothing runs beside the conversion")
        XCTAssertTrue(runner.backgroundConversions.isEmpty)

        converter.release.open()
        let done = try await until(id, in: runner) { $0.stage == .done }
        XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.mp4", "video.en.srt", "video.en.zh.srt"])
    }

    func testHardwareDecodableAV1KeepsTheOriginalInBothConversionLanes() async throws {
        for sequential in [false, true] {
            let run = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            let converter = BGConverter()
            converter.release.open()
            let runner = makeRunner(
                converter: converter, translator: BGTranslator(),
                cloud: sequential ? BGCloudRecognizer() : nil, folder: run
            )
            runner.playbackHardwareDecodes = { $0 == "av1" }
            let id = enqueue(in: runner, mode: .srtOnly, folder: run)
            let done = try await until(id, in: runner) { $0.stage == .done }
            XCTAssertTrue(converter.inputs.isEmpty)
            XCTAssertFalse(done.isConversionPending)
            XCTAssertNil(done.playbackConversionNote)
            XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.webm", "video.en.srt", "video.en.zh.srt"])
            assertEveryResultFileExists(done)
        }
    }

    // MARK: - Failure

    /// A conversion that fails behind the translation leaves only its note: the
    /// translation keeps its own stage and progress.
    func testAFailedConversionDoesNotStopTheProgressInFront() async throws {
        let converter = BGConverter()
        converter.output = .fails
        converter.release.open()
        let translator = BGTranslator()
        translator.holds = true
        let runner = makeRunner(converter: converter, translator: translator)
        let id = enqueue(in: runner, mode: .srtOnly)

        let failed = try await until(id, in: runner) { $0.playbackConversionNote != nil }
        XCTAssertEqual(failed.stage, .translating)
        XCTAssertEqual(failed.progressPhase, .translate, "The translation keeps its phase")
        XCTAssertFalse(failed.isConversionPending)
        XCTAssertNil(failed.backgroundConversionProgress)

        translator.release.open()
        let moving = try await until(id, in: runner) { $0.progressPhase == .translate && $0.progress == 0.5 }
        XCTAssertEqual(moving.stage, .translating)
        translator.finish.open()

        let done = try await until(id, in: runner) { $0.stage == .done }
        let original = folder.appendingPathComponent("video.webm")
        XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.webm", "video.en.srt", "video.en.zh.srt"])
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "original")
        XCTAssertEqual(done.statusText, CoreL10n.t(L.Queue.playbackConversionKeptOriginal))
    }

    /// The translation fails while the conversion still runs: the task ends partly done
    /// only once the conversion ended, with the converted video, as converting first did.
    func testAFailedTranslationEndsWithTheConvertedVideo() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        translator.fails = true
        let runner = makeRunner(converter: converter, translator: translator)
        let id = enqueue(in: runner, mode: .srtOnly)

        _ = try await until(id, in: runner) { $0.progressPhase == .transcode && $0.postDownloadProcessingKind == .transcoding }
        XCTAssertEqual(translator.calls, 1)
        converter.release.open()
        let ended = try await until(id, in: runner) { $0.stage.isFailed || $0.stage == .done }
        XCTAssertTrue(ended.partialFailure)
        XCTAssertEqual(ended.resultFiles.map(\.lastPathComponent), ["video.mp4", "video.en.srt"])
        XCTAssertFalse(ended.isConversionPending)
        assertEveryResultFileExists(ended)

        let sequentialFolder = folder.appendingPathComponent("sequential", isDirectory: true)
        try FileManager.default.createDirectory(at: sequentialFolder, withIntermediateDirectories: true)
        let sequentialConverter = BGConverter()
        sequentialConverter.release.open()
        let sequentialTranslator = BGTranslator()
        sequentialTranslator.fails = true
        let sequential = makeRunner(
            converter: sequentialConverter, translator: sequentialTranslator, cloud: BGCloudRecognizer(), folder: sequentialFolder
        )
        let other = enqueue(in: sequential, mode: .srtOnly, folder: sequentialFolder)
        let reference = try await until(other, in: sequential) { $0.stage.isFailed || $0.stage == .done }
        XCTAssertEqual(ended.stage, reference.stage)
        XCTAssertEqual(ended.statusText, reference.statusText)
        XCTAssertEqual(ended.resultFiles.map(\.lastPathComponent), reference.resultFiles.map(\.lastPathComponent))
    }

    // MARK: - Cancel, pause, resume

    func testCancellingStopsTheConversionAndTheTranslation() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        translator.holds = true
        let converting = expectation(description: "converting")
        let translating = expectation(description: "translating")
        converter.onStart = { _, _ in converting.fulfill() }
        translator.onStart = { translating.fulfill() }
        let translationStopped = expectation(description: "translation stopped")
        translator.onCancelled = { translationStopped.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator)
        let id = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [converting, translating], timeout: 10)

        runner.cancel(id)
        await fulfillment(of: [translationStopped], timeout: 10)
        let cancelled = try await until(id, in: runner) { $0.stage == .cancelled }
        XCTAssertTrue(try XCTUnwrap(converter.controls.first).isCancelled, "The conversion's own token is cancelled")
        XCTAssertTrue(cancelled.isConversionPending, "A retry converts the kept file")
        XCTAssertEqual(cancelled.resultFiles.map(\.lastPathComponent), ["video.webm", "video.en.srt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("video.webm").path))
        XCTAssertNil(cancelled.backgroundConversionProgress)
        XCTAssertNil(cancelled.task)
        XCTAssertTrue(runner.backgroundConversions.isEmpty)
        XCTAssertTrue(runner.conversionHolding.isEmpty)
        XCTAssertTrue(translator.wasCancelled)
    }

    /// Pausing gives up the conversion's download slot too. Resuming lets the
    /// translation go on at once; the conversion first gets its slot back.
    func testPauseAndResumeWithTheSlotTakenMeanwhile() async throws {
        let converter = BGConverter()
        converter.waitsWhilePaused = true
        let translator = BGTranslator()
        translator.holds = true
        let converting = expectation(description: "converting")
        let translating = expectation(description: "translating")
        converter.onStart = { _, _ in converting.fulfill() }
        translator.onStart = { translating.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator)
        runner.maxConcurrentDownloads = 1
        let first = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [converting, translating], timeout: 10)
        let child = try XCTUnwrap(converter.controls.first)

        // A second download waits for the slot the conversion holds…
        let secondStarted = expectation(description: "second download started")
        let secondRelease = BGLatch()
        engine(of: runner).plan(
            videoID: "plain", files: [("plain.mp4", "plain")], hold: secondRelease, onStart: { secondStarted.fulfill() }
        )
        let second = enqueue(in: runner, mode: .off, videoID: "plain")
        _ = try await until(second, in: runner) { $0.statusText == CoreL10n.t(L.Queue.waitingForDownloadSlot) }

        // …and gets it once the first task pauses.
        XCTAssertTrue(runner.pause(first))
        XCTAssertTrue(child.isPaused)
        await fulfillment(of: [secondStarted], timeout: 10)

        XCTAssertTrue(runner.resume(first))
        let parent = try XCTUnwrap(runner.items.first { $0.id == first }?.control)
        XCTAssertFalse(parent.isPaused, "The translation goes on at once")
        XCTAssertTrue(child.isPaused, "The conversion waits for its slot")
        translator.release.open()
        translator.finish.open()
        _ = try await until(first, in: runner) { $0.translatedSubtitle != nil }
        converter.release.open()
        XCTAssertTrue(child.isPaused)

        secondRelease.open()
        _ = try await until(second, in: runner) { $0.stage == .done }
        let done = try await until(first, in: runner) { $0.stage == .done }
        XCTAssertFalse(child.isPaused)
        XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.mp4", "video.en.srt", "video.en.zh.srt"])
        assertNoSlotIsLeft(runner)
    }

    /// While the app draws an AV1 video itself (TV4) the conversion behind the task runs
    /// in the background band, never paused, and comes back after; a pause the person
    /// chose meanwhile stays.
    func testSoftwarePlaybackLowersTheConversionAndAPauseOutlastsIt() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        translator.holds = true
        let converting = expectation(description: "converting")
        converter.onStart = { _, _ in converting.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator)
        let id = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [converting], timeout: 10)
        let child = try XCTUnwrap(converter.controls.first)
        XCTAssertFalse(child.runsAtBackgroundPriority)

        runner.setSoftwarePlaybackActive(true)
        XCTAssertTrue(child.runsAtBackgroundPriority, "Lowered while the picture is drawn")
        XCTAssertFalse(child.isPaused, "Lowered, not paused")

        XCTAssertTrue(runner.pause(id))
        runner.setSoftwarePlaybackActive(false)
        XCTAssertFalse(child.runsAtBackgroundPriority)
        XCTAssertTrue(child.isPaused, "The person's pause is not undone by the end of playback")

        XCTAssertTrue(runner.resume(id))
        translator.release.open()
        translator.finish.open()
        converter.release.open()
        _ = try await until(id, in: runner) { $0.stage == .done }
    }

    /// A conversion run in front (the run can use cloud recognition) is lowered
    /// too while the app draws a video, and goes back to full speed after; the
    /// steps after it are not left lowered.
    func testAConversionInFrontIsLoweredDuringSoftwarePlayback() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        let started = expectation(description: "conversion started")
        converter.onStart = { _, _ in started.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator, cloud: BGCloudRecognizer())
        let id = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [started], timeout: 10)
        let control = try XCTUnwrap(converter.controls.first)
        XCTAssertFalse(control.runsAtBackgroundPriority)
        runner.setSoftwarePlaybackActive(true)
        XCTAssertTrue(control.runsAtBackgroundPriority, "Lowered while the picture is drawn")
        XCTAssertFalse(control.isPaused, "Lowered, not paused")
        runner.setSoftwarePlaybackActive(false)
        XCTAssertFalse(control.runsAtBackgroundPriority)

        runner.setSoftwarePlaybackActive(true)
        converter.release.open()
        _ = try await until(id, in: runner) { $0.stage == .done }
        XCTAssertFalse(control.runsAtBackgroundPriority, "Only the conversion was lowered")
        XCTAssertTrue(runner.foregroundPlaybackConversions.isEmpty)
    }

    /// A conversion that starts while the app draws a video starts lowered.
    func testAConversionThatStartsDuringSoftwarePlaybackStartsLowered() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        let converting = expectation(description: "converting")
        converter.onStart = { _, _ in converting.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator)
        runner.setSoftwarePlaybackActive(true)
        let id = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [converting], timeout: 10)
        XCTAssertTrue(try XCTUnwrap(converter.controls.first).runsAtBackgroundPriority)
        converter.release.open()
        _ = try await until(id, in: runner) { $0.stage == .done }
    }

    /// Paused between the download and the start of the conversion: the slot was given
    /// up already, and the conversion takes it back after the task resumes.
    func testPausedBeforeTheConversionStarts() async throws {
        let converter = BGConverter()
        converter.waitsWhilePaused = true
        converter.release.open()
        let runner = makeRunner(converter: converter, translator: BGTranslator())
        runner.maxConcurrentDownloads = 1
        let probing = expectation(description: "probing")
        let probe = BGLatch()
        let shape = runner.playbackShape
        runner.playbackShape = { url in
            if url.pathExtension == "webm" {
                probing.fulfill()
                await probe.wait()
            }
            return await shape(url)
        }
        let id = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [probing], timeout: 10)

        XCTAssertTrue(runner.pause(id))
        XCTAssertTrue(runner.downloadPool.hasFreeSlot, "Pausing gave the slot up")
        let started = expectation(description: "conversion started")
        converter.onStart = { _, control in
            XCTAssertTrue(control.isPaused, "It starts paused")
            started.fulfill()
        }
        probe.open()
        await fulfillment(of: [started], timeout: 10)
        XCTAssertNotNil(runner.conversionResumePool[id])

        XCTAssertTrue(runner.resume(id))
        let done = try await until(id, in: runner) { $0.stage == .done }
        XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.mp4", "video.en.srt", "video.en.zh.srt"])
        assertNoSlotIsLeft(runner)
    }

    /// Paused between the download and the start of the conversion, and resumed while
    /// another download holds the only slot: the download step ends before the slot is
    /// back. The slot that comes back goes to the conversion, and nothing keeps it after.
    func testResumedBeforeTheConversionStartsWhileTheSlotIsTaken() async throws {
        let converter = BGConverter()
        converter.waitsWhilePaused = true
        let runner = makeRunner(converter: converter, translator: BGTranslator())
        runner.maxConcurrentDownloads = 1
        let probing = expectation(description: "probing")
        let probe = BGLatch()
        let shape = runner.playbackShape
        runner.playbackShape = { url in
            if url.pathExtension == "webm" {
                probing.fulfill()
                await probe.wait()
            }
            return await shape(url)
        }
        let first = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [probing], timeout: 10)
        XCTAssertTrue(runner.pause(first))

        // Another download takes the slot the paused task gave up…
        let secondStarted = expectation(description: "second download started")
        let secondRelease = BGLatch()
        engine(of: runner).plan(
            videoID: "plain", files: [("plain.mp4", "plain")], hold: secondRelease, onStart: { secondStarted.fulfill() }
        )
        let second = enqueue(in: runner, mode: .off, videoID: "plain")
        await fulfillment(of: [secondStarted], timeout: 10)

        // …so resuming waits for it, while the conversion starts (paused) meanwhile.
        XCTAssertTrue(runner.resume(first))
        let started = expectation(description: "conversion started")
        converter.onStart = { _, control in
            XCTAssertTrue(control.isPaused, "It starts paused: the task has no slot yet")
            started.fulfill()
        }
        probe.open()
        await fulfillment(of: [started], timeout: 10)

        secondRelease.open()
        _ = try await until(second, in: runner) { $0.stage == .done }
        _ = try await until(first, in: runner) { $0.translatedSubtitle != nil }
        XCTAssertNotNil(runner.conversionHolding[first], "The slot that came back is the conversion's")
        XCTAssertNil(runner.holdingPool[first])
        XCTAssertFalse(runner.downloadPool.hasFreeSlot)
        converter.release.open()
        let done = try await until(first, in: runner) { $0.stage == .done }
        XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.mp4", "video.en.srt", "video.en.zh.srt"])
        assertNoSlotIsLeft(runner)
    }

    /// The same without a conversion: the download step ends before the resumed task has
    /// its slot back. The slot that comes back is not kept for the rest of the task.
    func testResumedAfterTheDownloadWithNoConversionLeavesNoSlotBehind() async throws {
        let runner = makeRunner(converter: BGConverter(), translator: BGTranslator())
        runner.maxConcurrentDownloads = 1
        let probing = expectation(description: "probing")
        let probe = BGLatch()
        let shape = runner.playbackShape
        runner.playbackShape = { url in
            if url.lastPathComponent == "video.mp4" {
                probing.fulfill()
                await probe.wait()
            }
            return await shape(url)
        }
        engine(of: runner).plan(videoID: "video", files: [("video.mp4", "plain"), ("video.en.srt", Self.english)])
        let request = makeRequest()
        let first = runner.enqueue(info: info(for: request), request: request, chineseMode: .srtOnly, settings: AppSettings())
        await fulfillment(of: [probing], timeout: 10)
        XCTAssertTrue(runner.pause(first))

        let secondStarted = expectation(description: "second download started")
        let secondRelease = BGLatch()
        engine(of: runner).plan(
            videoID: "plain", files: [("plain.mp4", "plain")], hold: secondRelease, onStart: { secondStarted.fulfill() }
        )
        let second = enqueue(in: runner, mode: .off, videoID: "plain")
        await fulfillment(of: [secondStarted], timeout: 10)

        XCTAssertTrue(runner.resume(first))
        probe.open()
        secondRelease.open()
        _ = try await until(second, in: runner) { $0.stage == .done }
        let done = try await until(first, in: runner) { $0.stage == .done }
        XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.mp4", "video.en.srt", "video.en.zh.srt"])
        assertNoSlotIsLeft(runner)
    }

    /// The conversion finishes while its task is paused: nobody takes its given-up slot back.
    func testAConversionThatEndsWhilePausedLeavesNoSlotBehind() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        translator.holds = true
        let converting = expectation(description: "converting")
        converter.onStart = { _, _ in converting.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator)
        runner.maxConcurrentDownloads = 1
        let id = enqueue(in: runner, mode: .srtOnly)
        await fulfillment(of: [converting], timeout: 10)

        XCTAssertTrue(runner.pause(id))
        XCTAssertNotNil(runner.conversionResumePool[id])
        converter.release.open()
        _ = try await until(id, in: runner) { $0.conversionOutput != nil }
        XCTAssertNil(runner.conversionResumePool[id], "Nothing is taken back on resume")
        XCTAssertTrue(runner.downloadPool.hasFreeSlot)

        XCTAssertTrue(runner.resume(id))
        translator.release.open()
        translator.finish.open()
        _ = try await until(id, in: runner) { $0.stage == .done }
        assertNoSlotIsLeft(runner)
    }

    // MARK: - Waiting before a paid stage, or for the subtitle choice

    func testWaitingBeforeAPaidTranslationStopsTheConversionAndKeepsItPending() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        let converting = expectation(description: "converting")
        converting.assertForOverFulfill = false
        converter.onStart = { _, _ in converting.fulfill() }
        let runner = makeRunner(converter: converter, translator: translator)
        let record = try makeRecord(stage: .translating)

        XCTAssertTrue(runner.resume(record: record))
        let waiting = try await until(record.id, in: runner) { $0.awaitingPaidConfirmation != nil }
        await fulfillment(of: [converting], timeout: 10)
        XCTAssertEqual(waiting.awaitingPaidConfirmation, .translation)
        XCTAssertTrue(waiting.isConversionPending, "Continue converts again")
        XCTAssertTrue(try XCTUnwrap(converter.controls.first).isCancelled)
        XCTAssertFalse(waiting.control.isCancelled, "Only the conversion was stopped")
        XCTAssertNil(waiting.task)
        XCTAssertNil(waiting.backgroundConversionProgress)
        XCTAssertEqual(translator.calls, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("video.webm").path))
        XCTAssertTrue(runner.backgroundConversions.isEmpty)
        assertNoSlotIsLeft(runner)

        converter.release.open()
        XCTAssertTrue(runner.continueAfterConfirmation(record.id))
        let done = try await until(record.id, in: runner) { $0.stage == .done }
        XCTAssertEqual(converter.inputs.count, 2)
        XCTAssertEqual(translator.calls, 1)
        XCTAssertTrue(done.resultFiles.contains { $0.lastPathComponent == "video.mp4" })
        XCTAssertFalse(done.isConversionPending)
        assertEveryResultFileExists(done)
    }

    func testResumingDoesNotPayAgainAndConvertsTheKeptFile() async throws {
        let converter = BGConverter()
        converter.release.open()
        let translator = BGTranslator()
        let runner = makeRunner(converter: converter, translator: translator)
        let translated = folder.appendingPathComponent("video.en.zh.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: translated, atomically: true, encoding: .utf8)
        var record = try makeRecord(stage: .translating, extra: [translated])
        record.translatedSubtitle = translated.path

        XCTAssertTrue(runner.resume(record: record))
        let done = try await until(record.id, in: runner) { $0.stage == .done }
        XCTAssertEqual(translator.calls, 0, "The paid translation is reused")
        XCTAssertEqual(converter.inputs.map(\.lastPathComponent), ["video.webm"])
        XCTAssertTrue(done.resultFiles.contains { $0.lastPathComponent == "video.mp4" })
        XCTAssertFalse(done.resultFiles.contains { $0.lastPathComponent == "video.webm" })
        assertEveryResultFileExists(done)
    }

    func testResumingTakesAConversionThatFinishedBeforeTheQuit() async throws {
        let converter = BGConverter()
        converter.onStart = { _, _ in XCTFail("A finished conversion is not run again") }
        let translator = BGTranslator()
        let runner = makeRunner(converter: converter, translator: translator)
        let translated = folder.appendingPathComponent("video.en.zh.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: translated, atomically: true, encoding: .utf8)
        let converted = folder.appendingPathComponent("video.mp4")
        try Data("hevc".utf8).write(to: converted)
        var record = try makeRecord(stage: .translating, extra: [translated])
        record.translatedSubtitle = translated.path
        record.conversionOutput = converted.path

        XCTAssertTrue(runner.resume(record: record))
        XCTAssertEqual(runner.items.first?.conversionOutput, converted)
        let done = try await until(record.id, in: runner) { $0.stage == .done }
        XCTAssertEqual(translator.calls, 0)
        XCTAssertTrue(converter.inputs.isEmpty)
        XCTAssertEqual(done.resultFiles.map(\.lastPathComponent), ["video.mp4", "video.en.srt", "video.en.zh.srt"])
        XCTAssertEqual(done.downloadedVideo, converted)
        XCTAssertFalse(done.isConversionPending)
        XCTAssertNil(done.conversionOutput)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("video.webm").path))
    }

    /// The person may answer which subtitle to use while the video converts. The task
    /// waits for the conversion before it asks, then looks at the choice again.
    func testWaitingForTheSubtitleChoiceWaitsForTheConversionFirst() async throws {
        let converter = BGConverter()
        let translator = BGTranslator()
        let runner = makeRunner(converter: converter, translator: translator)
        let id = enqueuePlatformTarget(in: runner)

        let joined = try await until(id, in: runner) { $0.progressPhase == .transcode }
        XCTAssertFalse(joined.awaitingSubtitleSourceChoice, "It does not stop to ask while converting")
        XCTAssertTrue(runner.choosePlatformTargetSubtitle(id, use: .platform))
        converter.release.open()

        let done = try await until(id, in: runner) { $0.stage == .done || $0.stage.isFailed }
        XCTAssertEqual(done.stage, .done)
        XCTAssertTrue(done.usedPlatformTranslation)
        XCTAssertEqual(translator.calls, 0)
        XCTAssertTrue(done.resultFiles.contains { $0.lastPathComponent == "video.mp4" })
        assertEveryResultFileExists(done)
    }

    func testWithoutAnAnswerTheTaskAsksOnceTheConversionEnded() async throws {
        let converter = BGConverter()
        let runner = makeRunner(converter: converter, translator: BGTranslator())
        let id = enqueuePlatformTarget(in: runner)

        _ = try await until(id, in: runner) { $0.progressPhase == .transcode }
        converter.release.open()
        let waiting = try await until(id, in: runner) { $0.awaitingSubtitleSourceChoice }
        XCTAssertNil(waiting.task)
        XCTAssertFalse(waiting.isConversionPending)
        XCTAssertTrue(waiting.resultFiles.contains { $0.lastPathComponent == "video.mp4" })
        XCTAssertFalse(waiting.resultFiles.contains { $0.lastPathComponent == "video.webm" })
        assertEveryResultFileExists(waiting)
        XCTAssertTrue(runner.backgroundConversions.isEmpty)
    }

    // MARK: - Helpers

    private struct Outcome {
        var stage: PipelineRunner.ItemStage
        var files: [String]
        var downloadedVideo: String?
        var statusText: String?
        var note: String?
        var isConversionPending: Bool
        var partialFailure: Bool
        var allFilesExist: Bool
    }

    private func runToTheEnd(
        mode: ChineseSubtitleMode,
        sequential: Bool,
        releasesLate: Bool,
        fails: Bool = false
    ) async throws -> Outcome {
        let run = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let converter = BGConverter()
        if fails { converter.output = .fails }
        if !releasesLate { converter.release.open() }
        let runner = makeRunner(
            converter: converter,
            translator: BGTranslator(),
            burner: BGBurner(),
            cloud: sequential ? BGCloudRecognizer() : nil,
            folder: run
        )
        let id = enqueue(in: runner, mode: mode, folder: run)
        if releasesLate {
            _ = try await until(id, in: runner) { $0.progressPhase == .transcode }
            converter.release.open()
        }
        let item = try await until(id, in: runner) { $0.stage == .done || $0.stage.isFailed }
        return Outcome(
            stage: item.stage,
            files: item.resultFiles.map(\.lastPathComponent),
            downloadedVideo: item.downloadedVideo?.lastPathComponent,
            statusText: item.statusText,
            note: item.playbackConversionNote,
            isConversionPending: item.isConversionPending,
            partialFailure: item.partialFailure,
            allFilesExist: item.resultFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        )
    }

    private func makeRunner(
        converter: BGConverter,
        translator: BGTranslator,
        burner: BGBurner = BGBurner(),
        local: BGLocalRecognizer? = nil,
        cloud: BGCloudRecognizer? = nil,
        folder: URL? = nil
    ) -> PipelineRunner {
        let engine = BGScriptedEngine(folder: folder ?? self.folder)
        let runner = PipelineRunner(
            engine: engine,
            localASRGenerator: local,
            cloudASRGenerator: cloud,
            makeTranslator: { _ in translator },
            makeBurner: { burner },
            needsHEVCRelabel: { _ in false },
            concurrencySettings: AppSettings()
        )
        engines[ObjectIdentifier(runner)] = engine
        runner.availableCapacity = { _ in nil }
        runner.playbackHardwareDecodes = { _ in false }
        runner.playbackShape = { url in
            switch (try? String(contentsOf: url, encoding: .utf8)) ?? "" {
            case "hevc": return ("hevc", 3840, 2160)
            case "plain": return ("h264", 1920, 1080)
            default: return ("av1", 3840, 2160)
            }
        }
        runner.playbackConverter = { video, _, _, control, progress in
            try await converter.convert(video: video, control: control, progress: progress)
        }
        watcher.attach(to: runner)
        return runner
    }

    private func engine(of runner: PipelineRunner) -> BGScriptedEngine {
        engines[ObjectIdentifier(runner)]!
    }

    private var engines: [ObjectIdentifier: BGScriptedEngine] = [:]

    private func makeRequest(
        videoID: String = "video",
        folder: URL? = nil,
        tracks: [SubtitleChoice] = [],
        primary: String? = nil,
        policy: SubtitleSourcePolicy = .autoBest,
        langs: [String] = ["en"]
    ) -> DownloadRequest {
        DownloadRequest(
            url: "https://example.test/watch?v=\(videoID)",
            videoID: videoID,
            formatID: Self.automatic,
            subtitleLangs: langs,
            autoSubtitleLangs: [],
            subtitleTracks: tracks,
            primarySubtitleTrackID: primary,
            preferredSubtitleLanguageCode: primary == nil ? nil : "en",
            subtitleSourcePolicy: policy,
            destinationDirectory: folder ?? self.folder,
            preferredTitle: videoID,
            outputFormat: .original
        )
    }

    private func info(for request: DownloadRequest) -> VideoInfo {
        VideoInfo(
            sourceURL: request.url, videoID: request.videoID, title: request.videoID, durationText: nil,
            thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: Self.automatic, label: "Best")], subtitles: []
        )
    }

    /// A 4K AV1 `video.webm` with an English subtitle, downloaded fresh.
    private func enqueue(
        in runner: PipelineRunner,
        mode: ChineseSubtitleMode,
        settings: AppSettings = AppSettings(),
        folder: URL? = nil,
        videoID: String = "video"
    ) -> UUID {
        let engine = engine(of: runner)
        if videoID == "video" {
            engine.plan(videoID: "video", files: [("video.webm", "original"), ("video.en.srt", Self.english)])
        }
        let request = makeRequest(videoID: videoID, folder: folder)
        return runner.enqueue(info: info(for: request), request: request, chineseMode: mode, settings: settings)
    }

    /// The video comes with its own Simplified Chinese subtitle, and the person has not
    /// said yet whether to use it.
    private func enqueuePlatformTarget(in runner: PipelineRunner) -> UUID {
        engine(of: runner).plan(videoID: "video", files: [
            ("video.webm", "original"), ("video.en.srt", Self.english), ("video.zh-Hans.srt", Self.chinese),
        ])
        let source = SubtitleChoice(languageCode: "en", label: "English", sourceKind: .manual, provider: "youtube")
        let target = PlatformTargetSubtitle.marked(
            SubtitleChoice(languageCode: "zh-Hans", label: "Chinese (Simplified)", sourceKind: .manual, provider: "youtube"),
            use: .ask,
            aiFallbackAllowed: true
        )
        let request = makeRequest(tracks: [source, target], primary: source.id, langs: ["en", "zh-Hans"])
        return runner.enqueue(info: info(for: request), request: request, chineseMode: .srtOnly, settings: GlossFixtures.settings())
    }

    /// A task killed while translating, with its AV1 video and English subtitle kept and
    /// its conversion unfinished; the translation (an LLM) costs money.
    private func makeRecord(stage: JobRecord.Stage, extra: [URL] = []) throws -> JobRecord {
        let video = folder.appendingPathComponent("video.webm")
        try Data("original".utf8).write(to: video)
        let subtitle = folder.appendingPathComponent("video.en.srt")
        try Self.english.write(to: subtitle, atomically: true, encoding: .utf8)
        let request = makeRequest()
        var item = PipelineRunner.PipelineItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: "video",
            thumbnailURL: nil,
            info: info(for: request),
            request: request,
            chineseMode: .srtOnly,
            settings: GlossFixtures.settings(),
            stage: .translating,
            progress: nil,
            overallProgress: nil,
            speedText: nil,
            remainingSeconds: nil,
            progressPhase: nil,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: false),
            workPlan: TaskWorkPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: false),
            statusText: nil,
            resultFiles: [video, subtitle] + extra,
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
        item.downloadedVideo = video
        item.isConversionPending = true
        var record = try XCTUnwrap(JobRecord(item: item))
        record.stage = stage
        XCTAssertEqual(record.paidStagesStarted, [.translation])
        return record
    }

    private func until(
        _ id: UUID,
        in runner: PipelineRunner,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping (PipelineRunner.PipelineItem) -> Bool
    ) async throws -> PipelineRunner.PipelineItem {
        if let item = runner.items.first(where: { $0.id == id }), condition(item) { return item }
        let reached = expectation(description: "condition at line \(line)")
        let found = FoundItem()
        watcher.add(id: id, condition: condition) { item in
            found.item = item
            reached.fulfill()
        }
        await fulfillment(of: [reached], timeout: 15)
        guard let item = found.item else {
            let current = runner.items.first { $0.id == id }
            XCTFail("Not reached; stage \(String(describing: current?.stage)), status \(String(describing: current?.statusText))", file: file, line: line)
            throw CancellationError()
        }
        return item
    }

    private func assertEveryResultFileExists(_ item: PipelineRunner.PipelineItem, file: StaticString = #filePath, line: UInt = #line) {
        for url in item.resultFiles {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) is gone", file: file, line: line)
        }
    }

    private func assertNoSlotIsLeft(_ runner: PipelineRunner, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(runner.conversionHolding.isEmpty, file: file, line: line)
        XCTAssertTrue(runner.conversionResumePool.isEmpty, file: file, line: line)
        XCTAssertTrue(runner.holdingPool.isEmpty, file: file, line: line)
        XCTAssertTrue(runner.resumePool.isEmpty, file: file, line: line)
        XCTAssertTrue(runner.downloadPool.hasFreeSlot, file: file, line: line)
    }

    nonisolated static let english = """
    1
    00:00:01,000 --> 00:00:03,000
    The meeting starts with a short introduction.

    2
    00:00:04,000 --> 00:00:06,000
    Everyone shares the main thing they want to finish.

    3
    00:00:07,000 --> 00:00:09,000
    We compare the results before making a decision.
    """

    nonisolated static let chinese = """
    1
    00:00:01,000 --> 00:00:03,000
    会议从一段简短的介绍开始。

    2
    00:00:04,000 --> 00:00:06,000
    每个人说说今天最想完成的事。

    3
    00:00:07,000 --> 00:00:09,000
    我们先比较结果，再做决定。
    """
}

// MARK: - The linked token

final class LinkedTaskControlTokenTests: XCTestCase {
    func testThePausesAndTheCancelOfTheParentReachTheChild() {
        let parent = TaskControlToken()
        let child = parent.makeLinkedChild()
        XCTAssertFalse(child.isPaused)

        XCTAssertTrue(parent.pause())
        XCTAssertTrue(child.isPaused)
        XCTAssertTrue(parent.resume())
        XCTAssertFalse(child.isPaused)

        parent.cancel()
        XCTAssertTrue(child.isCancelled)
    }

    func testCancellingTheChildLeavesTheParentAlone() {
        let parent = TaskControlToken()
        let child = parent.makeLinkedChild()
        child.cancel()
        XCTAssertTrue(child.isCancelled)
        XCTAssertFalse(parent.isCancelled)
        XCTAssertTrue(parent.pause())
        XCTAssertFalse(child.isPaused, "A cancelled child stays cancelled, not paused")
    }

    func testAChildOfAPausedOrCancelledParentStartsThatWay() {
        let paused = TaskControlToken()
        paused.pause()
        XCTAssertTrue(paused.makeLinkedChild().isPaused)

        let cancelled = TaskControlToken()
        cancelled.cancel()
        XCTAssertTrue(cancelled.makeLinkedChild().isCancelled)
    }

    /// The child's own pause outlasts the parent's resume: the conversion waits for its
    /// slot while the translation goes on.
    func testTheChildsOwnPauseOutlastsTheParentsResume() async throws {
        let parent = TaskControlToken()
        let child = parent.makeLinkedChild()
        parent.pause()
        XCTAssertTrue(child.pause())
        XCTAssertTrue(parent.resume())
        XCTAssertFalse(parent.isPaused)
        XCTAssertTrue(child.isPaused)

        let passed = expectation(description: "the child's gate opens")
        let waiting = Task {
            try await child.gate()
            passed.fulfill()
        }
        XCTAssertTrue(child.resume())
        await fulfillment(of: [passed], timeout: 5)
        _ = try await waiting.value
        try await parent.gate()
    }

    func testThePIDsOfTheChildComeFirst() {
        let parent = TaskControlToken()
        let child = parent.makeLinkedChild()
        XCTAssertEqual(parent.currentPIDs, [])
        parent.setActivePID(222)
        XCTAssertEqual(parent.currentPIDs, [222])
        child.setActivePID(111)
        XCTAssertEqual(parent.currentPIDs, [111, 222])
        XCTAssertEqual(parent.currentPID, 222, "The own pid stays what it was")
        child.setActivePID(0)
        parent.setActivePID(0)
        XCTAssertEqual(parent.currentPIDs, [])
    }
}

// MARK: - Progress with a concurrent phase

final class ConcurrentPhaseProgressTests: XCTestCase {
    private let plan = TaskWorkPlan(
        shouldExtractAudio: true, shouldRunASR: true, shouldSegmentSubtitles: true,
        shouldTranscode: true, shouldTranslate: true, shouldBurn: true,
        downloadUnits: 2, speechRecognitionUnits: 6, transcodeUnits: 2, translateUnits: 6, burnUnits: 4
    )

    func testWithoutAConcurrentPhaseNothingChanges() {
        for phase in [QueueProgressPhase.download, .speechRecognition, .translate, .burn] {
            for progress in [0, 0.3, 1] as [Double] {
                XCTAssertEqual(
                    QueueProgressEstimator.taskOverallProgress(
                        workPlan: plan, currentPhase: phase, phaseProgress: progress,
                        concurrentPhaseProgress: [:], previousOverallProgress: 0.1
                    ),
                    QueueProgressEstimator.taskOverallProgress(
                        workPlan: plan, currentPhase: phase, phaseProgress: progress, previousOverallProgress: 0.1
                    )
                )
            }
        }
    }

    func testAConversionBehindRecognitionOnlyAdds() throws {
        let alone = try XCTUnwrap(QueueProgressEstimator.taskOverallProgress(
            workPlan: plan, currentPhase: .speechRecognition, phaseProgress: 0.5, previousOverallProgress: nil
        ))
        let together = try XCTUnwrap(QueueProgressEstimator.taskOverallProgress(
            workPlan: plan, currentPhase: .speechRecognition, phaseProgress: 0.5,
            concurrentPhaseProgress: [.transcode: 0.5], previousOverallProgress: nil
        ))
        XCTAssertEqual(together, alone + 0.5 * 2 / plan.totalUnits, accuracy: 0.0001)
    }

    func testAConversionBehindTranslationCountsWithItsOwnFraction() throws {
        let done = try XCTUnwrap(QueueProgressEstimator.taskOverallProgress(
            workPlan: plan, currentPhase: .translate, phaseProgress: 0.5, previousOverallProgress: nil
        ))
        let halfway = try XCTUnwrap(QueueProgressEstimator.taskOverallProgress(
            workPlan: plan, currentPhase: .translate, phaseProgress: 0.5,
            concurrentPhaseProgress: [.transcode: 0.25], previousOverallProgress: nil
        ))
        XCTAssertEqual(halfway, done - 0.75 * 2 / plan.totalUnits, accuracy: 0.0001)
        let never = QueueProgressEstimator.taskOverallProgress(
            workPlan: plan, currentPhase: .translate, phaseProgress: 0.5,
            concurrentPhaseProgress: [.transcode: 0.25], previousOverallProgress: done
        )
        XCTAssertEqual(never, done, "It never goes back")
    }
}

// MARK: - What the job record and the writer lock keep

final class BackgroundConversionRecordTests: XCTestCase {
    func testTheNewKeysAreLeftOutWhenUnusedAndOldFilesStillRead() throws {
        let identity = ProcessIdentity(pid: 42, startTime: 7, executablePath: "/bin/ffmpeg")
        let single = JobWriterLock(owner: nil, writer: identity)
        let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(single), encoding: .utf8))
        XCTAssertFalse(encoded.contains("otherWriters"))
        XCTAssertNil(JobWriterLock(owner: nil, writer: identity, otherWriters: []).otherWriters)
        let old = #"{"writer":{"pid":42,"startTime":7,"executablePath":"/bin/ffmpeg"}}"#
        let decoded = try JSONDecoder().decode(JobWriterLock.self, from: Data(old.utf8))
        XCTAssertNil(decoded.otherWriters)
        XCTAssertEqual(decoded.writers, [identity])

        let other = ProcessIdentity(pid: 43, startTime: 8, executablePath: "/bin/whisper")
        let both = JobWriterLock(owner: nil, writer: identity, otherWriters: [other])
        let roundTrip = try JSONDecoder().decode(JobWriterLock.self, from: JSONEncoder().encode(both))
        XCTAssertEqual(roundTrip, both)
        XCTAssertEqual(roundTrip.writers, [identity, other])
    }

    func testTheJobRecordKeepsAFinishedConversionThatWasNotTakenYet() throws {
        let folder = FileManager.default.temporaryDirectory
        let request = DownloadRequest(
            url: "https://example.test/v", videoID: "v", formatID: "best",
            subtitleLangs: [], autoSubtitleLangs: [], destinationDirectory: folder
        )
        var item = PipelineRunner.PipelineItem(
            id: UUID(), libraryItemID: UUID(), libraryVersionID: UUID(), title: "v", thumbnailURL: nil,
            info: VideoInfo(sourceURL: request.url, videoID: "v", title: "v", durationText: nil, thumbnailURL: nil,
                            uploader: nil, formats: [], subtitles: []),
            request: request, chineseMode: .off, settings: AppSettings(), stage: .downloading,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false),
            workPlan: TaskWorkPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false),
            resultFiles: [], isPaused: false, control: TaskControlToken(), skipDownloadWhenStarted: false
        )
        let without = try XCTUnwrap(JobRecord(item: item))
        XCTAssertNil(without.conversionOutput)
        let plain = try XCTUnwrap(String(data: JSONEncoder().encode(without), encoding: .utf8))
        XCTAssertFalse(plain.contains("conversionOutput"), "Left out of the file, as before")
        XCTAssertEqual(try JSONDecoder().decode(JobRecord.self, from: Data(plain.utf8)), without)

        item.conversionOutput = folder.appendingPathComponent("v.mp4")
        item.backgroundConversionProgress = 0.4
        let with = try XCTUnwrap(JobRecord(item: item))
        XCTAssertEqual(with.conversionOutput, folder.appendingPathComponent("v.mp4").path)
        XCTAssertEqual(try JSONDecoder().decode(JobRecord.self, from: JSONEncoder().encode(with)), with)
        XCTAssertFalse(
            String(data: try JSONEncoder().encode(with), encoding: .utf8)!.contains("backgroundConversionProgress"),
            "The progress stays in memory"
        )
    }

    /// Both writers a force quit left behind (the conversion and recognition) are
    /// stopped before the resumed task starts its own.
    @MainActor
    func testAResumedRunStopsEveryWriterItWasLeft() async throws {
        let first = try startSleeper()
        let second = try startSleeper()
        defer {
            if first.isRunning { first.terminate() }
            if second.isRunning { second.terminate() }
        }
        let firstIdentity = try XCTUnwrap(ProcessIdentity.current(pid: first.processIdentifier))
        let secondIdentity = try XCTUnwrap(ProcessIdentity.current(pid: second.processIdentifier))
        let lock = JobWriterLock(
            owner: ProcessIdentity(pid: 1, startTime: 0, executablePath: "/gone"),
            writer: firstIdentity,
            otherWriters: [secondIdentity]
        )
        XCTAssertEqual(lock.orphanedWriters, [firstIdentity, secondIdentity])

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-orphans-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("video.mp4")
        try Data("video".utf8).write(to: video)
        let request = DownloadRequest(
            url: "https://example.test/v", videoID: "v", formatID: "best",
            subtitleLangs: [], autoSubtitleLangs: [], destinationDirectory: folder
        )
        var item = PipelineRunner.PipelineItem(
            id: UUID(), libraryItemID: UUID(), libraryVersionID: UUID(), title: "v", thumbnailURL: nil,
            info: VideoInfo(sourceURL: request.url, videoID: "v", title: "v", durationText: nil, thumbnailURL: nil,
                            uploader: nil, formats: [], subtitles: []),
            request: request, chineseMode: .off, settings: AppSettings(), stage: .downloading,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false),
            workPlan: TaskWorkPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false),
            resultFiles: [video], isPaused: false, control: TaskControlToken(), skipDownloadWhenStarted: false
        )
        item.downloadedVideo = video
        let record = try XCTUnwrap(JobRecord(item: item))

        let runner = PipelineRunner(engine: BGScriptedEngine(folder: folder), needsHEVCRelabel: { _ in false },
                                    concurrencySettings: AppSettings())
        runner.availableCapacity = { _ in nil }
        let signalled = SignalledWriters()
        runner.signalOrphanedWriter = { writer, signal in
            signalled.record(writer.pid, signal)
            PipelineRunner.signalOrphanedWriterTree(writer, signal)
        }
        runner.orphanedWriterPollNanoseconds = 20_000_000
        XCTAssertTrue(runner.resume(record: record, writerLock: lock))
        XCTAssertEqual(runner.items.first?.resumePlan?.otherOrphanedWriters, [secondIdentity])

        let done = expectation(description: "done")
        let watcher = BGItemWatcher()
        watcher.attach(to: runner)
        watcher.add(id: record.id, condition: { $0.stage == .done }) { _ in done.fulfill() }
        if runner.items.first?.stage == .done { done.fulfill() }
        await fulfillment(of: [done], timeout: 15)
        XCTAssertFalse(firstIdentity.isRunning)
        XCTAssertFalse(secondIdentity.isRunning)
        XCTAssertEqual(Set(signalled.pids(for: SIGINT)), [first.processIdentifier, second.processIdentifier])
    }

    private func startSleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return process
    }
}

// MARK: - Keep-awake and the recognition audio

final class BackgroundConversionSideEffectTests: XCTestCase {
    /// The keep-awake stall check sees the conversion's progress as a change, so a step
    /// in front that waits a long time for a slot does not let the Mac sleep mid-conversion.
    @MainActor
    func testTheKeepAwakeSnapshotChangesWithTheConversionBehind() {
        let request = DownloadRequest(
            url: "https://example.test/v", videoID: "v", formatID: "best",
            subtitleLangs: [], autoSubtitleLangs: [], destinationDirectory: FileManager.default.temporaryDirectory
        )
        var item = PipelineRunner.PipelineItem(
            id: UUID(), libraryItemID: UUID(), libraryVersionID: UUID(), title: "v", thumbnailURL: nil,
            info: VideoInfo(sourceURL: request.url, videoID: "v", title: "v", durationText: nil, thumbnailURL: nil,
                            uploader: nil, formats: [], subtitles: []),
            request: request, chineseMode: .srtOnly, settings: AppSettings(), stage: .translating,
            progressPlan: QueueProgressPlan(shouldTranscode: true, shouldTranslate: true, shouldBurn: false),
            workPlan: TaskWorkPlan(shouldTranscode: true, shouldTranslate: true, shouldBurn: false),
            resultFiles: [], isPaused: false, control: TaskControlToken(), skipDownloadWhenStarted: false
        )
        item.progressPhase = .translate
        let alone = item.keepAwakeActivity.stage
        XCTAssertFalse(alone.contains("conversion"), "Unchanged without a conversion behind")
        item.backgroundConversionProgress = 0.10
        let first = item.keepAwakeActivity.stage
        item.backgroundConversionProgress = 0.11
        XCTAssertNotEqual(first, item.keepAwakeActivity.stage)
        XCTAssertNotEqual(alone, first)
    }

    /// The audio for recognition moves to its name only once ffmpeg finished: a run that
    /// fails half-way leaves neither a short wav (which the next run would reuse) nor the
    /// partial file.
    func testTheRecognitionAudioAppearsOnlyWhenComplete() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-atomic-wav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("audio.wav")
        func script(_ body: String, name: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try "#!/bin/sh\nfor out; do :; done\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let extractor = ProcessASRAudioExtractor()

        let failing = try script("printf half > \"$out\"\nexit 3", name: "fail.sh")
        do {
            _ = try await extractor.extractAudio(
                plan: ASRAudioExtractionPlan(ffmpegURL: failing, inputURL: directory.appendingPathComponent("v.mp4"), outputURL: output),
                control: nil
            ) { _ in }
            XCTFail("A failed extraction must throw")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "No short wav under the final name")
        var left = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".wav") }
        XCTAssertEqual(left, [], "The partial file is removed")

        let working = try script("printf whole > \"$out\"", name: "ok.sh")
        let plan = ASRAudioExtractionPlan(ffmpegURL: working, inputURL: directory.appendingPathComponent("v.mp4"), outputURL: output)
        let url = try await extractor.extractAudio(plan: plan, control: nil) { _ in }
        XCTAssertEqual(url, output)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "whole")
        left = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".wav") }
        XCTAssertEqual(left, ["audio.wav"])
    }
}

// MARK: - Fakes

/// Waiters go on once it is opened; a cancelled task goes on too.
final class BGLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    var isOpen: Bool { lock.withLock { opened } }

    func open() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        let ticket = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if opened || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters[ticket] = continuation
                lock.unlock()
            }
        } onCancel: {
            let waiter = lock.withLock { waiters.removeValue(forKey: ticket) }
            waiter?.resume()
        }
    }
}

@MainActor
final class BGItemWatcher {
    private struct Waiter {
        let id: UUID
        let condition: (PipelineRunner.PipelineItem) -> Bool
        let reached: (PipelineRunner.PipelineItem) -> Void
    }

    private var waiters: [Waiter] = []

    func attach(to runner: PipelineRunner) {
        runner.onChange = { [weak self] items in self?.check(items) }
    }

    func add(
        id: UUID,
        condition: @escaping (PipelineRunner.PipelineItem) -> Bool,
        reached: @escaping (PipelineRunner.PipelineItem) -> Void
    ) {
        waiters.append(Waiter(id: id, condition: condition, reached: reached))
    }

    private func check(_ items: [PipelineRunner.PipelineItem]) {
        var waiting: [Waiter] = []
        var reached: [(Waiter, PipelineRunner.PipelineItem)] = []
        for waiter in waiters {
            if let item = items.first(where: { $0.id == waiter.id }), waiter.condition(item) {
                reached.append((waiter, item))
            } else {
                waiting.append(waiter)
            }
        }
        waiters = waiting
        for (waiter, item) in reached { waiter.reached(item) }
    }
}

@MainActor
private final class FoundItem {
    var item: PipelineRunner.PipelineItem?
}

/// Writes the files planned for a video id; may wait on a latch first.
final class BGScriptedEngine: DownloadEngine, @unchecked Sendable {
    private struct Plan {
        var files: [(String, String)]
        var hold: BGLatch?
        var onStart: (@Sendable () -> Void)?
    }

    let folder: URL
    private let lock = NSLock()
    private var plans: [String: Plan] = [:]

    init(folder: URL) {
        self.folder = folder
    }

    func plan(videoID: String, files: [(String, String)], hold: BGLatch? = nil, onStart: (@Sendable () -> Void)? = nil) {
        lock.withLock { plans[videoID] = Plan(files: files, hold: hold, onStart: onStart) }
    }

    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }

    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        guard let plan = lock.withLock({ plans[request.videoID] }) else {
            throw MoongateError.downloadFailed("no plan for \(request.videoID)")
        }
        plan.onStart?()
        if let hold = plan.hold { await hold.wait() }
        if Task.isCancelled || control?.isCancelled == true { throw MoongateError.cancelled }
        var files: [URL] = []
        for (name, content) in plan.files {
            let url = request.destinationDirectory.appendingPathComponent(name)
            try content.write(to: url, atomically: true, encoding: .utf8)
            files.append(url)
        }
        return DownloadResult(files: files)
    }

    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}

/// Stands in for the H.265 conversion: reports a first fraction, waits for `release`,
/// then writes the converted file (a new `.mp4`, or the same file in place) or fails.
final class BGConverter: @unchecked Sendable {
    enum Output { case newFile, samePath, fails }

    let release = BGLatch()
    private let lock = NSLock()
    private var _output = Output.newFile
    private var _inputs: [URL] = []
    private var _controls: [TaskControlToken] = []
    private var _onStart: (@Sendable (URL, TaskControlToken) -> Void)?
    private var _waitsWhilePaused = false
    private var _firstProgress = 0.25

    var output: Output { get { lock.withLock { _output } } set { lock.withLock { _output = newValue } } }
    var inputs: [URL] { lock.withLock { _inputs } }
    var controls: [TaskControlToken] { lock.withLock { _controls } }
    var onStart: (@Sendable (URL, TaskControlToken) -> Void)? {
        get { lock.withLock { _onStart } } set { lock.withLock { _onStart = newValue } }
    }
    /// Like ffmpeg under SIGSTOP: once released, it waits while its token is paused.
    var waitsWhilePaused: Bool {
        get { lock.withLock { _waitsWhilePaused } } set { lock.withLock { _waitsWhilePaused = newValue } }
    }
    var firstProgress: Double {
        get { lock.withLock { _firstProgress } } set { lock.withLock { _firstProgress = newValue } }
    }

    func convert(
        video: URL,
        control: TaskControlToken,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let start = lock.withLock { () -> (@Sendable (URL, TaskControlToken) -> Void)? in
            _inputs.append(video)
            _controls.append(control)
            return _onStart
        }
        start?(video, control)
        progress(firstProgress)
        await release.wait()
        if Task.isCancelled || control.isCancelled { throw MoongateError.cancelled }
        if waitsWhilePaused { try await control.gate() }
        progress(1)
        switch output {
        case .newFile:
            let converted = video.deletingPathExtension().appendingPathExtension("mp4")
            try Data("hevc".utf8).write(to: converted)
            return converted
        case .samePath:
            try Data("hevc".utf8).write(to: video, options: .atomic)
            return video
        case .fails:
            throw MoongateError.burnFailed("no encoder")
        }
    }
}

/// A paid translator: `release` holds it before it reports half-way, `finish` before it
/// writes. Both are open unless `holds`.
final class BGTranslator: SubtitleTranslator, @unchecked Sendable {
    let release = BGLatch()
    let finish = BGLatch()
    private let lock = NSLock()
    private var _calls = 0
    private var _cancelled = false
    private var _onStart: (@Sendable () -> Void)?

    var calls: Int { lock.withLock { _calls } }
    var wasCancelled: Bool { lock.withLock { _cancelled } }
    var onStart: (@Sendable () -> Void)? { get { lock.withLock { _onStart } } set { lock.withLock { _onStart = newValue } } }
    private var _onCancelled: (@Sendable () -> Void)?
    private var _holds = false
    private var _fails = false
    var fails: Bool { get { lock.withLock { _fails } } set { lock.withLock { _fails = newValue } } }
    /// When set, it waits for `release` and then `finish`; otherwise it runs straight through.
    var holds: Bool { get { lock.withLock { _holds } } set { lock.withLock { _holds = newValue } } }
    var onCancelled: (@Sendable () -> Void)? {
        get { lock.withLock { _onCancelled } } set { lock.withLock { _onCancelled = newValue } }
    }

    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let start = lock.withLock { () -> (@Sendable () -> Void)? in
            _calls += 1
            return _onStart
        }
        start?()
        await waitFor(release, control: control)
        try checkCancelled(control)
        try await control?.gate()
        progress(0.5)
        await waitFor(finish, control: control)
        try checkCancelled(control)
        if fails { throw MoongateError.translateFailed("service down") }
        let output = srtFile.deletingPathExtension().appendingPathExtension("zh.srt")
        try "1\n00:00:01,000 --> 00:00:03,000\n你好\n".write(to: output, atomically: true, encoding: .utf8)
        progress(1)
        return output
    }

    private func waitFor(_ latch: BGLatch, control: TaskControlToken?) async {
        if holds { await latch.wait() }
    }

    private func checkCancelled(_ control: TaskControlToken?) throws {
        if Task.isCancelled || control?.isCancelled == true {
            let cancelled = lock.withLock { () -> (@Sendable () -> Void)? in
                _cancelled = true
                return _onCancelled
            }
            cancelled?()
            throw MoongateError.cancelled
        }
    }
}

final class BGBurner: SubtitleBurner, @unchecked Sendable {
    private let lock = NSLock()
    private var _videos: [URL] = []
    var videos: [URL] { lock.withLock { _videos } }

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
        lock.withLock { _videos.append(video) }
        let output = video.deletingPathExtension().appendingPathExtension("burned.mp4")
        try Data("burned".utf8).write(to: output)
        progress(1)
        return output
    }
}

final class BGLocalRecognizer: LocalASRSubtitleGenerator, @unchecked Sendable {
    let release = BGLatch()
    private let lock = NSLock()
    private var _seen: [String] = []
    private var _onStart: (@Sendable () -> Void)?
    var holds = false
    var seenContents: [String] { lock.withLock { _seen } }
    var onStart: (@Sendable () -> Void)? { get { lock.withLock { _onStart } } set { lock.withLock { _onStart = newValue } } }

    func generateSourceSubtitle(
        videoFile: URL,
        languageCode: String,
        promptMetadata: ASRPromptMetadata?,
        control: TaskControlToken?,
        progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> GeneratedLocalASRSource {
        let content = (try? String(contentsOf: videoFile, encoding: .utf8)) ?? ""
        let start = lock.withLock { () -> (@Sendable () -> Void)? in
            _seen.append(content)
            return _onStart
        }
        start?()
        if holds { await release.wait() }
        if Task.isCancelled || control?.isCancelled == true { throw MoongateError.cancelled }
        let output = videoFile.deletingPathExtension().appendingPathExtension("local-asr.en.srt")
        try BackgroundPlaybackConversionTests.english.write(to: output, atomically: true, encoding: .utf8)
        return GeneratedLocalASRSource(url: output, confidence: nil)
    }
}

/// Present only so the run can use cloud recognition; never called in these tests.
final class BGCloudRecognizer: CloudASRSubtitleGenerator, @unchecked Sendable {
    func generateSourceSubtitle(
        videoFile: URL,
        languageCode: String,
        promptMetadata: ASRPromptMetadata?,
        control: TaskControlToken?
    ) async throws -> GeneratedCloudASRSource {
        XCTFail("cloud recognition is not used here")
        throw MoongateError.cancelled
    }
}

final class ScreenTextCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _videos: [URL] = []
    var videos: [URL] { lock.withLock { _videos } }
    func record(_ video: URL) { lock.withLock { _videos.append(video) } }
}

final class SignalledWriters: @unchecked Sendable {
    private let lock = NSLock()
    private var signals: [(Int32, Int32)] = []
    func record(_ pid: Int32, _ signal: Int32) { lock.withLock { signals.append((pid, signal)) } }
    func pids(for signal: Int32) -> [Int32] { lock.withLock { signals.filter { $0.1 == signal }.map(\.0) } }
}
