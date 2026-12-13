import Foundation
import MoongateMobileCore
import XCTest
@testable import MoongateCore

/// The on-screen text step inside a task. The picture is "read" by a fake, the model is a
/// fake sender, and every run reuses a video and a subtitle already on disk: nothing is
/// downloaded, recognised, uploaded or encoded.
@MainActor
final class ScreenTextPipelineTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("screen-text-pipeline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: The stage on its own

    func testTheStageWritesWhatTheModelChoseAndHidesWhatItSkipped() async throws {
        let sender = ScreenTextFakeSender { _ in "t1|3|仅限出口\nt9|3|没问过" }
        let stage = ScreenTextStage(
            recognise: { _, _, _, _ in Self.recognition() },
            cachedRecognition: { _, _ in nil },
            sender: sender.send,
            now: { Date(timeIntervalSince1970: 1_000) }
        )
        let translated = directory.appendingPathComponent("clip.en.zh-Hans.srt")
        let input = ScreenTextStage.Input(
            video: directory.appendingPathComponent("clip.mp4"), translatedSubtitle: translated, sourceSubtitle: nil,
            settings: Self.settings(), sourceLanguage: "en", title: "A clip"
        )

        let output = try await stage.selectAndWrite(Self.recognition(), input: input, control: nil) { _ in }

        XCTAssertEqual(output.sidecar.lastPathComponent, "clip.en.zh-Hans.screen.json")
        XCTAssertEqual(output.shownCount, 1)
        XCTAssertFalse(output.imagesRejected)
        let document = try XCTUnwrap(ScreenTextDocument.load(from: output.sidecar))
        XCTAssertEqual(document.targetLanguage, "zh-Hans")
        XCTAssertEqual(document.stages.recognised.completedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(document.stages.selected.completedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(document.items.map(\.id), ["t1", "t2"], "The ids are ours; the model's own id is nowhere")

        let shown = try XCTUnwrap(document.items.first { $0.id == "t1" })
        XCTAssertEqual(shown.decision, .shown)
        XCTAssertEqual(shown.translation, "仅限出口")
        XCTAssertEqual(shown.importance, 3)
        XCTAssertNotNil(shown.placement)
        let skipped = try XCTUnwrap(document.items.first { $0.id == "t2" })
        XCTAssertEqual(skipped.decision, .hidden)
        XCTAssertEqual(skipped.reason, .notSelected, "The model said nothing about it")
        XCTAssertNil(skipped.translation)

        XCTAssertEqual(ScreenTextStage.completedSidecar(forTranslatedSubtitle: translated), output.sidecar)
        XCTAssertEqual(sender.calls.count, 1)
        XCTAssertFalse(try XCTUnwrap(sender.calls.first).contains(where: \.isImage), "No consent, no pictures")
    }

    func testPicturesAreOnlyCutOutOnceThePersonAgreed() async throws {
        for consent in [false, true] {
            let sender = ScreenTextFakeSender { _ in "t1|3|仅限出口" }
            let asked = ScreenTextCounter()
            let stage = ScreenTextStage(
                recognise: { _, _, _, _ in Self.recognition() },
                cachedRecognition: { _, _ in nil },
                sender: sender.send,
                crops: { _ in
                    asked.increment()
                    return { _ in Data([0xFF, 0xD8]) }
                }
            )
            var settings = Self.settings()
            settings.screenTextJudgement = .textWithScreenshots
            settings.screenTextScreenshotConsentAccepted = consent
            let input = ScreenTextStage.Input(
                video: directory.appendingPathComponent("clip.mp4"),
                translatedSubtitle: directory.appendingPathComponent("consent-\(consent).zh-Hans.srt"),
                sourceSubtitle: nil, settings: settings, sourceLanguage: "en", title: nil
            )

            _ = try await stage.selectAndWrite(Self.recognition(), input: input, control: nil) { _ in }

            XCTAssertEqual(asked.value, consent ? 1 : 0)
            XCTAssertEqual(try XCTUnwrap(sender.calls.first).contains(where: \.isImage), consent)
        }
    }

    func testATextTheModelCallsOptionalIsKeptButNotDrawn() async throws {
        XCTAssertEqual(ScreenTextSelector.minimumShownImportance, 2)
        let sender = ScreenTextFakeSender { _ in "t1|1|仅限出口\nt2|2|每周销售报告" }
        let stage = ScreenTextStage(
            recognise: { _, _, _, _ in Self.recognition() }, cachedRecognition: { _, _ in nil }, sender: sender.send
        )
        let input = ScreenTextStage.Input(
            video: directory.appendingPathComponent("clip.mp4"),
            translatedSubtitle: directory.appendingPathComponent("optional.zh-Hans.srt"), sourceSubtitle: nil,
            settings: Self.settings(), sourceLanguage: "en", title: nil
        )

        let output = try await stage.selectAndWrite(Self.recognition(), input: input, control: nil) { _ in }

        XCTAssertEqual(output.shownCount, 1)
        let document = try XCTUnwrap(ScreenTextDocument.load(from: output.sidecar))
        let optional = try XCTUnwrap(document.items.first { $0.id == "t1" })
        XCTAssertEqual(optional.decision, .hidden, "“Could go either way” is not drawn beside the picture")
        XCTAssertEqual(optional.reason, .decorative)
        XCTAssertEqual(optional.importance, 1)
        XCTAssertEqual(optional.translation, "仅限出口", "What the model gave is kept")
        XCTAssertNil(optional.placement)
        let helpful = try XCTUnwrap(document.items.first { $0.id == "t2" })
        XCTAssertEqual(helpful.decision, .shown)
    }

    #if canImport(Vision) && canImport(AVFoundation)
    func testTheStageReadsItsCacheFromTheFolderItWasGiven() throws {
        let video = directory.appendingPathComponent("cached.mp4")
        try Data("video".utf8).write(to: video)
        let mine = directory.appendingPathComponent("state/cache/ScreenText", isDirectory: true)
        let key = try XCTUnwrap(ScreenTextRecognitionCache.key(for: video, sourceLanguage: "en"))
        ScreenTextRecognitionCache(directory: mine).store(Self.recognition(), key: key)
        let input = ScreenTextStage.Input(
            video: video, translatedSubtitle: directory.appendingPathComponent("cached.zh-Hans.srt"),
            sourceSubtitle: nil, settings: Self.settings(), sourceLanguage: "en", title: nil
        )

        XCTAssertTrue(ScreenTextStage(cacheDirectory: mine).hasCachedRecognition(input))
        let other = directory.appendingPathComponent("other-state/cache/ScreenText", isDirectory: true)
        XCTAssertFalse(
            ScreenTextStage(cacheDirectory: other).hasCachedRecognition(input),
            "A run with another state directory never sees this one's readings"
        )

        let layout = CLIStateLayout(root: directory.appendingPathComponent("state", isDirectory: true))
        XCTAssertEqual(layout.screenTextCacheDirectory.standardizedFileURL, mine.standardizedFileURL)
    }
    #endif

    func testNothingToAskMeansNoModelCallAndAFinishedSidecar() async throws {
        let sender = ScreenTextFakeSender { _ in
            XCTFail("Nothing to ask")
            return ""
        }
        let stage = ScreenTextStage(
            recognise: { _, _, _, _ in ScreenTextRecognition(tracks: [], aspect: 16.0 / 9.0, duration: 60) },
            cachedRecognition: { _, _ in nil }, sender: sender.send
        )
        let translated = directory.appendingPathComponent("empty.zh-Hans.srt")
        let input = ScreenTextStage.Input(
            video: directory.appendingPathComponent("clip.mp4"), translatedSubtitle: translated, sourceSubtitle: nil,
            settings: Self.settings(), sourceLanguage: "en", title: nil
        )

        let output = try await stage.selectAndWrite(
            ScreenTextRecognition(tracks: [], aspect: 16.0 / 9.0, duration: 60), input: input, control: nil
        ) { _ in }

        XCTAssertEqual(output.shownCount, 0)
        XCTAssertNotNil(ScreenTextStage.completedSidecar(forTranslatedSubtitle: translated))
    }

    func testAHalfWrittenSidecarIsNotFinished() throws {
        let translated = directory.appendingPathComponent("half.zh-Hans.srt")
        XCTAssertNil(ScreenTextStage.completedSidecar(forTranslatedSubtitle: translated))
        var document = ScreenTextDocument(targetLanguage: "zh-Hans")
        document.stages.recognised = .init(completedAt: Date())
        try document.write(to: ScreenTextDocument.sidecarURL(forTranslatedSubtitle: translated))
        XCTAssertNil(ScreenTextStage.completedSidecar(forTranslatedSubtitle: translated))
    }

    // MARK: Inside a task

    func testATaskWithTheOptionOnWritesTheSidecarBeforeBurning() async throws {
        let fake = FakeScreenText()
        let burner = SidecarWatchingBurner()
        let runner = makeRunner(stage: fake.stage, burner: burner)
        let (id, _) = try enqueue(in: runner, mode: .burnIn, screenText: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertFalse(item.partialFailure)
        XCTAssertNil(item.screenTextNote)
        let sidecar = try XCTUnwrap(item.resultFiles.first { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
        XCTAssertEqual(sidecar.lastPathComponent, "video.local-asr.en.zh.screen.json")
        XCTAssertEqual(ScreenTextDocument.load(from: sidecar)?.items.first?.translation, "仅限出口")
        XCTAssertEqual(fake.recognitions.value, 1)
        XCTAssertEqual(fake.sender.calls.count, 1)
        XCTAssertEqual(burner.sidecarExistedAtBurn, [true], "Between the translation and the burn")
        XCTAssertTrue(item.workPlan.phases.contains { $0.phase == .screenText })
        XCTAssertEqual(item.stage, .done)
    }

    func testWithTheOptionOffNothingOfItRuns() async throws {
        let fake = FakeScreenText()
        let runner = makeRunner(stage: fake.stage)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, screenText: false)
        let (reference, _) = try enqueue(in: makeRunner(stage: fake.stage), mode: .srtOnly, screenText: false, name: "ref")
        _ = reference

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertEqual(fake.recognitions.value, 0)
        XCTAssertEqual(fake.sender.calls.count, 0)
        XCTAssertNil(item.screenTextNote)
        XCTAssertFalse(item.resultFiles.contains { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
        XCTAssertFalse(item.workPlan.phases.contains { $0.phase == .screenText })
        XCTAssertFalse((item.statusText ?? "").contains(" · "), "The finished sentence is the one it always was")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(names.contains { ScreenTextDocument.isSidecarFileName($0) })
    }

    func testAChoiceThatDoesNotTranslateNeverReadsThePicture() async throws {
        let fake = FakeScreenText()
        let runner = makeRunner(stage: fake.stage)
        let (id, _) = try enqueue(in: runner, mode: .off, screenText: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertEqual(fake.recognitions.value, 0)
        XCTAssertFalse(item.workPlan.phases.contains { $0.phase == .screenText })
    }

    func testAVideoWhoseFramesCannotBeReadStillFinishesWithANote() async throws {
        let fake = FakeScreenText(recognitionError: ScreenTextRecognitionError.cannotReadFrames(nil))
        let burner = SidecarWatchingBurner()
        let runner = makeRunner(stage: fake.stage, burner: burner)
        let (id, _) = try enqueue(in: runner, mode: .burnIn, screenText: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertFalse(item.partialFailure, "The subtitles are fine: this is not a partial failure")
        let reason = try XCTUnwrap(ScreenTextRecognitionError.cannotReadFrames(nil).errorDescription)
        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.ScreenText.noteNotFinished, reason))
        XCTAssertTrue(item.statusText?.hasSuffix(CoreL10n.t(L.ScreenText.noteNotFinished, reason)) == true,
                      "\(String(describing: item.statusText))")
        XCTAssertEqual(burner.sidecarExistedAtBurn, [false], "The burn still ran")
        XCTAssertEqual(fake.sender.calls.count, 0)
        XCTAssertFalse(item.resultFiles.contains { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
    }

    func testAModelFailureStillFinishesWithANote() async throws {
        let fake = FakeScreenText(reply: { _ in throw MoongateError.translateFailed("HTTP 500") })
        let runner = makeRunner(stage: fake.stage)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertFalse(item.partialFailure)
        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.ScreenText.noteNotFinished, "HTTP 500"))
        XCTAssertNil(ScreenTextStage.completedSidecar(
            forTranslatedSubtitle: directory.appendingPathComponent("video.local-asr.en.zh.srt")
        ))
    }

    func testAServiceThatRefusesPicturesLeavesANoteAndTheTranslations() async throws {
        let fake = FakeScreenText(
            reply: { parts in
                if parts.contains(where: \.isImage) {
                    throw ModelImageInputRejected(statusCode: 400, underlying: .translateFailed("no images"))
                }
                return "t1|3|仅限出口"
            },
            withCrops: true
        )
        let runner = makeRunner(stage: fake.stage)
        var settings = Self.settings()
        settings.screenTextJudgement = .textWithScreenshots
        settings.screenTextScreenshotConsentAccepted = true
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true, settings: settings)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.ScreenText.noteImagesUnsupported))
        XCTAssertEqual(fake.sender.calls.map { $0.contains(where: \.isImage) }, [true, false])
        XCTAssertTrue(item.resultFiles.contains { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
    }

    func testATranslationServiceThatIsNotAModelLeavesANote() async throws {
        let fake = FakeScreenText()
        let runner = makeRunner(stage: fake.stage)
        var settings = Self.settings()
        settings.translationFollowsDefault = false
        settings.translationEngine = .appleTranslationLowLatency
        XCTAssertFalse(ScreenTextStage.canSelect(with: settings))
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true, settings: settings)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertEqual(
            item.screenTextNote,
            CoreL10n.t(L.ScreenText.noteNotFinished, CoreL10n.t(L.ScreenText.reasonServiceUnsupported))
        )
        XCTAssertEqual(fake.recognitions.value, 0, "Not even read: nobody could translate it")
    }

    func testAFinishedSidecarIsKeptAndNothingRunsAgain() async throws {
        let fake = FakeScreenText()
        let runner = makeRunner(stage: fake.stage)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true)

        XCTAssertTrue(runner.start(id: id))
        _ = try await waitFor(id, in: runner) { $0.stage == .done }
        XCTAssertEqual(fake.recognitions.value, 1)

        // The same task once more: the translation is done again (as before this feature),
        // the finished on-screen text is not.
        runner.retry(id)
        let item = try await waitFor(id, in: runner) { $0.stage == .done && $0.task == nil }
        XCTAssertEqual(fake.recognitions.value, 1)
        XCTAssertEqual(fake.sender.calls.count, 1)
        XCTAssertTrue(item.resultFiles.contains { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
        XCTAssertNil(item.screenTextNote)
    }

    func testCancellingWhileThePictureIsReadCancelsTheTask() async throws {
        let fake = FakeScreenText(holdsRecognitionUntilCancelled: true)
        let runner = makeRunner(stage: fake.stage)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true)

        XCTAssertTrue(runner.start(id: id))
        let reading = try await waitFor(id, in: runner) { $0.progressPhase == .screenText && fake.recognitions.value == 1 }
        XCTAssertEqual(reading.stage, .translating, "No new stage: older builds must still read the job record")

        runner.cancel(id)
        let item = try await waitFor(id, in: runner) { $0.stage == .cancelled }
        XCTAssertNil(item.screenTextNote)
        XCTAssertEqual(fake.sender.calls.count, 0)
    }

    func testOnlyOnePictureIsReadAtATime() async throws {
        let fake = FakeScreenText(holdsRecognitionUntilCancelled: true)
        let runner = makeRunner(stage: fake.stage)
        let (first, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true, name: "first")
        let (second, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true, name: "second")

        XCTAssertTrue(runner.start(id: first))
        _ = try await waitFor(first, in: runner) { _ in fake.recognitions.value == 1 }
        XCTAssertTrue(runner.start(id: second))
        let waiting = try await waitFor(second, in: runner) { $0.statusText == CoreL10n.t(L.ScreenText.statusWaiting) }
        XCTAssertEqual(waiting.stage, .translating)
        XCTAssertEqual(fake.recognitions.value, 1)

        runner.cancel(first)
        _ = try await waitFor(second, in: runner) { _ in fake.recognitions.value == 2 }
        runner.cancel(second)
        _ = try await waitFor(second, in: runner) { $0.stage == .cancelled }
    }

    // MARK: Screenshots only on the person's current word

    func testATaskAddedWithConsentSendsNoPictureOnceThePersonSwitchedToTextOnly() async throws {
        for allowedNow in [true, false] {
            let fake = FakeScreenText(withCrops: true)
            let runner = makeRunner(stage: fake.stage)
            runner.screenshotUploadAllowed = { allowedNow }
            var settings = Self.settings()
            settings.screenTextJudgement = .textWithScreenshots
            settings.screenTextScreenshotConsentAccepted = true
            let (id, _) = try enqueue(
                in: runner, mode: .srtOnly, screenText: true, settings: settings, name: "consent-\(allowedNow)"
            )

            XCTAssertTrue(runner.start(id: id))
            let item = try await waitFor(id, in: runner) { $0.stage == .done }

            XCTAssertNil(item.screenTextNote)
            XCTAssertEqual(fake.sender.calls.count, 1)
            XCTAssertEqual(
                try XCTUnwrap(fake.sender.calls.first).contains(where: \.isImage), allowedNow,
                "The task froze its settings with consent; what counts is the answer when it runs"
            )
        }
    }

    func testTheCurrentAnswerNeverAddsPicturesToATaskThatSendsTextOnly() async throws {
        let fake = FakeScreenText(withCrops: true)
        let runner = makeRunner(stage: fake.stage)
        runner.screenshotUploadAllowed = { true }
        var settings = Self.settings()
        settings.screenTextJudgement = .textOnly
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true, settings: settings)

        XCTAssertTrue(runner.start(id: id))
        _ = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertFalse(try XCTUnwrap(fake.sender.calls.first).contains(where: \.isImage))
    }

    func testAResumedRunSendsNoPictureOnItsRecordsWord() async throws {
        let fake = FakeScreenText(hasCache: false, withCrops: true)
        let runner = makeRunner(stage: fake.stage)
        var settings = Self.settings()
        settings.screenTextEnabled = true
        settings.screenTextJudgement = .textWithScreenshots
        settings.screenTextScreenshotConsentAccepted = true
        let record = try interruptedRecord(settings: settings)

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertEqual(fake.sender.calls.count, 1)
        XCTAssertFalse(try XCTUnwrap(fake.sender.calls.first).contains(where: \.isImage))
    }

    // MARK: Pausing

    /// Reading the picture runs in this process and only stops at its next check. A pause
    /// that lands after the last one must not leave the single reading slot taken for good.
    func testAPauseThatLandsAsThePictureFinishesLeavesTheSlotFree() async throws {
        let gate = ScreenTextLatch()
        let recognitions = ScreenTextCounter()
        let sender = ScreenTextFakeSender { _ in "t1|3|仅限出口" }
        let stage = ScreenTextStage(
            recognise: { _, _, _, _ in
                recognitions.increment()
                // Past its last pause check: it finishes whatever the token says.
                if recognitions.value == 1 { await gate.wait() }
                return ScreenTextPipelineTests.recognition()
            },
            cachedRecognition: { _, _ in nil },
            sender: sender.send
        )
        let runner = makeRunner(stage: stage)
        let (first, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true, name: "first")
        let (second, _) = try enqueue(in: runner, mode: .srtOnly, screenText: true, name: "second")

        XCTAssertTrue(runner.start(id: first))
        _ = try await waitFor(first, in: runner) { _ in recognitions.value == 1 }
        XCTAssertTrue(runner.pause(first))
        await gate.open()
        // Give the step time to come back from reading while still paused.
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(runner.resume(first))
        _ = try await waitFor(first, in: runner) { $0.stage == .done }

        XCTAssertTrue(runner.start(id: second))
        let item = try await waitFor(second, in: runner) { $0.stage == .done }
        XCTAssertNil(item.screenTextNote)
        XCTAssertEqual(recognitions.value, 2)
        XCTAssertEqual(sender.calls.count, 2)
    }

    // MARK: After a force quit

    func testAResumedRunDoesNotAskTheModelAgainOnItsOwn() async throws {
        let fake = FakeScreenText(hasCache: true)
        let runner = makeRunner(stage: fake.stage)
        let record = try interruptedRecord()

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertFalse(item.partialFailure)
        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.ScreenText.noteResumeSkipped))
        XCTAssertEqual(fake.recognitions.value, 0)
        XCTAssertEqual(fake.sender.calls.count, 0, "It may have been asked, and paid for, before the force quit")
    }

    func testAResumedRunThatNeverReadThePictureRunsOnItsOwn() async throws {
        let fake = FakeScreenText(hasCache: false)
        let runner = makeRunner(stage: fake.stage)
        let record = try interruptedRecord()

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertNil(item.screenTextNote)
        XCTAssertEqual(fake.sender.calls.count, 1, "The model cannot have been asked before the picture was read")
    }

    func testAResumedRunAsksAgainWhenTheCallerConfirmedPaidWork() async throws {
        let fake = FakeScreenText(hasCache: true)
        let runner = makeRunner(stage: fake.stage)
        runner.confirmsScreenTextOnResume = true
        let record = try interruptedRecord()

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertNil(item.screenTextNote)
        XCTAssertEqual(fake.sender.calls.count, 1)
    }

    func testAResumedRunKeepsAFinishedSidecar() async throws {
        let fake = FakeScreenText(hasCache: true)
        let runner = makeRunner(stage: fake.stage)
        let record = try interruptedRecord()
        var document = ScreenTextDocument(targetLanguage: "zh-Hans")
        document.stages.selected = .init(completedAt: Date())
        let sidecar = directory.appendingPathComponent("video.local-asr.en.zh.screen.json")
        try document.write(to: sidecar)

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertNil(item.screenTextNote)
        XCTAssertTrue(item.resultFiles.contains { $0.standardizedFileURL == sidecar.standardizedFileURL })
        XCTAssertEqual(fake.sender.calls.count, 0)
    }

    // MARK: What a task remembers

    func testTheTasksOwnChoiceIsKeptInItsJobRecord() throws {
        XCTAssertTrue(JobRecord.keptSettingsKeys.contains("screenTextEnabled"))
        // Whether screenshots may be uploaded is never the record's to say: a resumed
        // run takes the person's current answer.
        XCTAssertFalse(JobRecord.keptSettingsKeys.contains("screenTextJudgement"))
        XCTAssertFalse(JobRecord.keptSettingsKeys.contains("screenTextScreenshotConsentAccepted"))
        var settings = Self.settings()
        settings.screenTextEnabled = true
        settings.screenTextJudgement = .textWithScreenshots
        settings.screenTextScreenshotConsentAccepted = true
        let record = try interruptedRecord(settings: settings)
        let restored = try XCTUnwrap(record.runSettings)
        XCTAssertTrue(restored.screenTextEnabled)
        XCTAssertFalse(restored.screenTextScreenshotConsentAccepted)
        XCTAssertEqual(restored.effectiveScreenTextJudgement, .textOnly, "Nothing is uploaded on an old record's word")

        // No new stage names: a build from before this feature reads the whole record.
        XCTAssertNil(JobRecord.PaidStage(rawValue: "screenText"))
        XCTAssertNil(JobRecord.Stage(rawValue: "screenText"))
    }

    func testThePhaseHasItsShareOfTheWork() {
        let with = TaskWorkPlan(shouldTranscode: false, shouldTranslate: true, shouldTranslateScreenText: true, shouldBurn: true)
        XCTAssertEqual(with.phases.map(\.phase), [.download, .translate, .screenText, .burn])
        let without = TaskWorkPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: true)
        XCTAssertEqual(without.phases.map(\.phase), [.download, .translate, .burn])
    }

    // MARK: Fixtures

    nonisolated static func settings() -> AppSettings {
        var settings = AppSettings(localASREnabled: true)
        settings.translationEngine = .openAICompatible
        settings.translationTargetLanguage = "zh-Hans"
        return settings
    }

    /// Two English texts a rule cannot decide: a sign and a caption.
    nonisolated static func recognition() -> ScreenTextRecognition {
        func track(_ text: String, _ box: ScreenTextBox, _ start: Double, _ end: Double) -> ScreenTextTrack {
            ScreenTextTrack(
                text: text, start: start, end: end, box: box,
                samples: [.init(time: start, box: box), .init(time: end, box: box)],
                drift: .init(), meanConfidence: 0.95
            )
        }
        return ScreenTextRecognition(
            tracks: [
                track("EXIT ONLY", ScreenTextBox(x: 0.1, y: 0.15, width: 0.3, height: 0.08), 5, 10),
                track("Weekly sales report", ScreenTextBox(x: 0.55, y: 0.5, width: 0.3, height: 0.06), 20, 26),
            ],
            aspect: 16.0 / 9.0,
            duration: 60
        )
    }

    private func makeRunner(stage: ScreenTextStage, burner: SidecarWatchingBurner = SidecarWatchingBurner()) -> PipelineRunner {
        let runner = PipelineRunner(
            engine: NoDownloadEngine(),
            makeTranslator: { _ in WritingTranslator() },
            makeBurner: { burner },
            needsHEVCRelabel: { _ in false }
        )
        runner.availableCapacity = { _ in nil }
        runner.screenTextStage = stage
        return runner
    }

    private func enqueue(
        in runner: PipelineRunner,
        mode: ChineseSubtitleMode,
        screenText: Bool,
        settings: AppSettings = ScreenTextPipelineTests.settings(),
        name: String = "video"
    ) throws -> (UUID, URL) {
        let video = directory.appendingPathComponent("\(name).mp4")
        try Data().write(to: video)
        let subtitle = directory.appendingPathComponent("\(name).local-asr.en.srt")
        try Self.englishSubtitle.write(to: subtitle, atomically: true, encoding: .utf8)
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        let request = DownloadRequest(
            url: "https://example.com/\(name)",
            videoID: "screen-\(name)",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: directory
        )
        var settings = settings
        settings.screenTextEnabled = screenText
        let id = runner.enqueueReprocess(
            info: VideoInfo(
                sourceURL: request.url, videoID: request.videoID, title: name, durationText: nil,
                thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
            ),
            request: request,
            chineseMode: mode,
            settings: settings,
            existingFiles: [video, subtitle],
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            startImmediately: false
        )
        return (id, video)
    }

    /// A task killed after its (paid) translation was written: the video, the recognised
    /// subtitle and the translation are on disk.
    private func interruptedRecord(settings: AppSettings? = nil) throws -> JobRecord {
        let video = directory.appendingPathComponent("video.mp4")
        try Data("video".utf8).write(to: video)
        let subtitle = directory.appendingPathComponent("video.local-asr.en.srt")
        try Self.englishSubtitle.write(to: subtitle, atomically: true, encoding: .utf8)
        let translated = directory.appendingPathComponent("video.local-asr.en.zh.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: translated, atomically: true, encoding: .utf8)

        var runSettings = settings ?? Self.settings()
        if settings == nil { runSettings.screenTextEnabled = true }
        XCTAssertTrue(PipelineRunner.translationCostsMoney(runSettings))

        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        let request = DownloadRequest(
            url: "https://www.youtube.com/watch?v=abc123",
            videoID: "abc123",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: directory,
            preferredTitle: "A title"
        )
        let info = VideoInfo(
            sourceURL: request.url, videoID: "abc123", title: "A title", durationText: "0:20",
            thumbnailURL: nil, uploader: nil,
            formats: [FormatChoice(id: "best", label: "Best", estimatedBytes: 1_000)], subtitles: []
        )
        let plan = QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false)
        var item = PipelineItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: info.title,
            thumbnailURL: nil,
            info: info,
            request: request,
            chineseMode: .srtOnly,
            settings: runSettings,
            stage: .downloading,
            progress: nil,
            overallProgress: nil,
            speedText: nil,
            remainingSeconds: nil,
            progressPhase: nil,
            progressPlan: plan,
            workPlan: TaskWorkPlan(queuePlan: plan),
            statusText: nil,
            resultFiles: [video, subtitle, translated],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
        item.downloadedVideo = video
        var record = try XCTUnwrap(JobRecord(item: item))
        record.stage = .translating
        record.paidStagesStarted = [.translation]
        record.translatedSubtitle = translated.path
        return record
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
        XCTFail("Timed out; stage \(String(describing: item?.stage)), status \(String(describing: item?.statusText)), "
            + "note \(String(describing: item?.screenTextNote))")
        throw CancellationError()
    }

    nonisolated static let englishSubtitle: String = {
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
    }()
}

// MARK: - Fakes

/// Holds callers until it is opened.
private actor ScreenTextLatch {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }
}

/// A stage whose picture reading and model are both made up.
private final class FakeScreenText: @unchecked Sendable {
    let recognitions = ScreenTextCounter()
    let sender: ScreenTextFakeSender
    private let recognitionError: Error?
    private let hasCache: Bool
    private let holds: Bool
    private let withCrops: Bool

    init(
        recognitionError: Error? = nil,
        reply: @escaping @Sendable ([ModelMessagePart]) throws -> String = { _ in "t1|3|仅限出口\nt2|0|" },
        hasCache: Bool = false,
        holdsRecognitionUntilCancelled: Bool = false,
        withCrops: Bool = false
    ) {
        self.recognitionError = recognitionError
        self.hasCache = hasCache
        holds = holdsRecognitionUntilCancelled
        self.withCrops = withCrops
        sender = ScreenTextFakeSender(reply: reply)
    }

    var stage: ScreenTextStage {
        ScreenTextStage(
            recognise: { [self] _, _, control, onEvent in
                recognitions.increment()
                onEvent(.progress(0.5))
                if holds {
                    while !(control?.isCancelled ?? true) { try await Task.sleep(nanoseconds: 10_000_000) }
                    throw MoongateError.cancelled
                }
                if let recognitionError { throw recognitionError }
                return ScreenTextPipelineTests.recognition()
            },
            cachedRecognition: { [hasCache] _, _ in hasCache ? ScreenTextPipelineTests.recognition() : nil },
            sender: sender.send,
            crops: { [withCrops] _ in withCrops ? { _ in Data([0xFF, 0xD8]) } : nil }
        )
    }
}

private final class WritingTranslator: SubtitleTranslator, @unchecked Sendable {
    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let output = srtFile.deletingPathExtension().appendingPathExtension("zh.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: output, atomically: true, encoding: .utf8)
        progress(1)
        return output
    }
}

/// Notes whether the on-screen text file was there when the burn started.
private final class SidecarWatchingBurner: SubtitleBurner, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Bool] = []
    var sidecarExistedAtBurn: [Bool] { lock.withLock { seen } }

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
        let folder = video.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        lock.withLock { seen.append(names.contains { ScreenTextDocument.isSidecarFileName($0) }) }
        let output = video.deletingPathExtension().appendingPathExtension("burned.mp4")
        try Data().write(to: output)
        progress(1)
        return output
    }
}

private struct NoDownloadEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        XCTFail("A run that reuses its files must not download")
        throw MoongateError.downloadFailed("not used")
    }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}
