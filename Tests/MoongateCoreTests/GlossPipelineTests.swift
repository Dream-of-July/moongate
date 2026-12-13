import Foundation
import MoongateMobileCore
import XCTest
@testable import MoongateCore

/// The term gloss step inside a task. Both models are fakes and every run reuses a
/// video and a subtitle already on disk: nothing is downloaded, recognised, looked up
/// or encoded.
@MainActor
final class GlossPipelineTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gloss-pipeline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Inside a task

    func testATaskWithGlossesOnWritesThemBeforeBurningAndBurnsThemIn() async throws {
        let fake = FakeGlosses()
        let burner = OverlayRecordingBurner()
        let runner = makeRunner(glosses: fake, burner: burner)
        let (id, _) = try enqueue(in: runner, mode: .burnIn, glosses: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertFalse(item.partialFailure)
        XCTAssertNil(item.screenTextNote)
        let sidecar = try XCTUnwrap(item.resultFiles.first { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
        XCTAssertEqual(sidecar.lastPathComponent, "video.local-asr.en.zh.screen.json")
        let document = try XCTUnwrap(ScreenTextDocument.load(from: sidecar))
        XCTAssertEqual(document.glosses.map(\.term), ["山姆·奥特曼", "英伟达"])
        XCTAssertEqual(document.items, [], "The on-screen text step was not asked for")
        XCTAssertEqual(fake.pick.calls.count, 1)
        XCTAssertEqual(fake.search.calls.count, 1)
        XCTAssertEqual(fake.screenTextRecognitions.value, 0)
        XCTAssertEqual(item.workPlan.phases.map(\.phase).suffix(3), [.translate, .glosses, .burn], "After the translation, before the burn")
        // The burn got the glosses, and nothing for the picture.
        let overlay = try XCTUnwrap(burner.overlays.first ?? nil)
        XCTAssertEqual(burner.overlays.count, 1)
        XCTAssertEqual(overlay.glosses.map(\.term), ["山姆·奥特曼", "英伟达"])
        XCTAssertFalse(overlay.hasScreenText)
    }

    func testWithTheOptionOffNothingOfItRuns() async throws {
        let fake = FakeGlosses()
        let burner = OverlayRecordingBurner()
        let runner = makeRunner(glosses: fake, burner: burner)
        let (id, _) = try enqueue(in: runner, mode: .burnIn, glosses: false)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertEqual(fake.pick.calls.count + fake.search.calls.count, 0)
        XCTAssertNil(item.screenTextNote)
        XCTAssertFalse(item.resultFiles.contains { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
        XCTAssertFalse(item.workPlan.phases.contains { $0.phase == .glosses })
        XCTAssertFalse((item.statusText ?? "").contains(" · "), "The finished sentence is the one it always was")
        XCTAssertEqual(burner.overlays.count, 1)
        XCTAssertNil(burner.overlays[0], "The burn is exactly what it is without the feature")
    }

    func testAChoiceThatDoesNotTranslateNeverAsks() async throws {
        let fake = FakeGlosses()
        let runner = makeRunner(glosses: fake)
        let (id, _) = try enqueue(in: runner, mode: .off, glosses: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertEqual(fake.pick.calls.count, 0)
        XCTAssertFalse(item.workPlan.phases.contains { $0.phase == .glosses })
    }

    func testBothStepsWriteIntoOneFile() async throws {
        let fake = FakeGlosses()
        let burner = OverlayRecordingBurner()
        let runner = makeRunner(glosses: fake, burner: burner)
        let (id, _) = try enqueue(in: runner, mode: .burnIn, glosses: true, screenText: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertNil(item.screenTextNote)
        let sidecars = item.resultFiles.filter { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) }
        XCTAssertEqual(sidecars.count, 1)
        let document = try XCTUnwrap(ScreenTextDocument.load(from: sidecars[0]))
        XCTAssertEqual(document.items.first?.translation, "仅限出口")
        XCTAssertEqual(document.glosses.map(\.term), ["山姆·奥特曼", "英伟达"])
        XCTAssertTrue(document.stages.selected.isComplete)
        XCTAssertTrue(document.stages.glossed.isComplete)
        XCTAssertEqual(item.workPlan.phases.map(\.phase).suffix(4), [.translate, .screenText, .glosses, .burn])
        let overlay = try XCTUnwrap(burner.overlays.first ?? nil)
        XCTAssertTrue(overlay.hasScreenText)
        XCTAssertTrue(overlay.hasGlosses)
    }

    // MARK: Whatever goes wrong, the task finishes

    func testAServiceThatCannotSearchLeavesTheReasonAndAsksNothing() async throws {
        let fake = FakeGlosses()
        let runner = makeRunner(glosses: fake)
        var settings = GlossFixtures.settings()
        settings.translationBaseURL = "https://llm.example.com"
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, glosses: true, settings: settings)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertFalse(item.partialFailure)
        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.Glosses.unavailableReason))
        XCTAssertTrue(item.statusText?.hasSuffix(CoreL10n.t(L.Glosses.unavailableReason)) == true, "\(String(describing: item.statusText))")
        XCTAssertEqual(fake.pick.calls.count + fake.search.calls.count, 0)
        XCTAssertFalse(item.resultFiles.contains { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
    }

    func testAFailedSearchStillFinishesWithANote() async throws {
        let fake = FakeGlosses(search: { _ in throw MoongateError.translateFailed("HTTP 500") })
        let burner = OverlayRecordingBurner()
        let runner = makeRunner(glosses: fake, burner: burner)
        let (id, _) = try enqueue(in: runner, mode: .burnIn, glosses: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertFalse(item.partialFailure, "The subtitles are fine: this is not a partial failure")
        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.Glosses.noteNotFinished, "HTTP 500"))
        XCTAssertNil(GlossStage.completedSidecar(
            forTranslatedSubtitle: directory.appendingPathComponent("video.local-asr.en.zh.srt")
        ))
        XCTAssertEqual(burner.overlays.count, 1, "The burn still ran")
        XCTAssertNil(burner.overlays[0])
    }

    func testAFailedPickStillFinishesWithANote() async throws {
        let fake = FakeGlosses(pick: { _ in throw MoongateError.translateFailed("HTTP 401") })
        let runner = makeRunner(glosses: fake)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, glosses: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.Glosses.noteNotFinished, "HTTP 401"))
        XCTAssertEqual(fake.search.calls.count, 0)
    }

    func testBothNotesAreKeptWhenBothStepsFail() async throws {
        let fake = FakeGlosses(
            search: { _ in throw MoongateError.translateFailed("HTTP 500") },
            screenTextError: ScreenTextRecognitionError.cannotReadFrames(nil)
        )
        let runner = makeRunner(glosses: fake)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, glosses: true, screenText: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        let picture = try XCTUnwrap(ScreenTextRecognitionError.cannotReadFrames(nil).errorDescription)
        XCTAssertEqual(
            item.screenTextNote,
            CoreL10n.t(L.ScreenText.noteNotFinished, picture) + " · " + CoreL10n.t(L.Glosses.noteNotFinished, "HTTP 500")
        )
        XCTAssertFalse(item.partialFailure)
    }

    func testGlossesAreMadeAgainForATranslationThatWasMadeAgain() async throws {
        // The second translation writes the name differently; the search answers for
        // whatever it is asked about.
        let fake = FakeGlosses(
            pick: { user in user.contains("萨姆·奥尔特曼") ? "1|萨姆·奥尔特曼|人物" : "1|山姆·奥特曼|人物" },
            search: { user in
                let term = String(user.prefix { $0 != "|" })
                let text = "\(term)|OpenAI CEO"
                return WebSearchModelReply(text: text, citations: [
                    GlossFixtures.citation("https://example.org/altman", covering: "OpenAI CEO", in: text),
                ])
            }
        )
        let translator = DocumentWritingTranslator()
        let runner = makeRunner(glosses: fake, translator: translator)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, glosses: true)
        let translated = directory.appendingPathComponent("video.local-asr.en.zh.srt")
        let sidecar = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: translated)

        XCTAssertTrue(runner.start(id: id))
        _ = try await waitFor(id, in: runner) { $0.stage == .done }
        XCTAssertEqual(fake.search.calls.count, 1)
        XCTAssertEqual(ScreenTextDocument.load(from: sidecar)?.glosses.map(\.term), ["山姆·奥特曼"])

        // The same task once more: the translation is done again, into the same file.
        // The glosses of the old wording would match nothing and quietly go missing.
        translator.rename("山姆·奥特曼", to: "萨姆·奥尔特曼")
        runner.retry(id)
        let item = try await waitFor(id, in: runner) { $0.stage == .done && $0.task == nil }
        XCTAssertEqual(fake.pick.calls.count, 2)
        XCTAssertEqual(fake.search.calls.count, 2)
        XCTAssertEqual(ScreenTextDocument.load(from: sidecar)?.glosses.map(\.term), ["萨姆·奥尔特曼"])
        XCTAssertNotNil(GlossStage.completedSidecar(forTranslatedSubtitle: translated))
        XCTAssertTrue(item.resultFiles.contains { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
        XCTAssertNil(item.screenTextNote)
    }

    func testOldGlossesDoNotOutliveANewTranslationWhenTheStepThenFails() async throws {
        let failing = LockedFlag()
        let fake = FakeGlosses(search: { _ in
            if failing.isSet { throw MoongateError.translateFailed("HTTP 500") }
            return GlossFixtures.searchReply()
        })
        let runner = makeRunner(glosses: fake)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, glosses: true)
        let translated = directory.appendingPathComponent("video.local-asr.en.zh.srt")

        XCTAssertTrue(runner.start(id: id))
        _ = try await waitFor(id, in: runner) { $0.stage == .done }
        XCTAssertNotNil(GlossStage.completedSidecar(forTranslatedSubtitle: translated))

        failing.set()
        runner.retry(id)
        let item = try await waitFor(id, in: runner) { $0.stage == .done && $0.task == nil }
        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.Glosses.noteNotFinished, "HTTP 500"))
        XCTAssertNil(GlossStage.completedSidecar(forTranslatedSubtitle: translated), "Not done for this translation")
        XCTAssertEqual(
            ScreenTextDocument.load(from: ScreenTextDocument.sidecarURL(forTranslatedSubtitle: translated))?.glosses, []
        )
    }

    func testExplanationsWithoutAnySourceLeaveANote() async throws {
        // The service cited nothing: every explanation is kept unchecked and none is shown.
        let fake = FakeGlosses(search: { _ in WebSearchModelReply(text: "山姆·奥特曼|OpenAI CEO\n英伟达|美国芯片公司") })
        let runner = makeRunner(glosses: fake)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, glosses: true)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertEqual(
            item.screenTextNote,
            CoreL10n.t(L.Glosses.noteNotFinished, CoreL10n.t(L.Glosses.reasonNoSources))
        )
        XCTAssertFalse(item.partialFailure)
        XCTAssertNil(item.progressPhase)
        XCTAssertTrue(item.resultFiles.contains { ScreenTextDocument.isSidecarFileName($0.lastPathComponent) })
    }

    func testCancellingWhileTermsAreLookedUpCancelsTheTask() async throws {
        let fake = FakeGlosses(holdsSearchUntilCancelled: true)
        let runner = makeRunner(glosses: fake)
        let (id, _) = try enqueue(in: runner, mode: .srtOnly, glosses: true)

        XCTAssertTrue(runner.start(id: id))
        let running = try await waitFor(id, in: runner) { _ in fake.search.calls.count == 1 }
        XCTAssertEqual(running.stage, .translating, "No new stage: older builds read the job record")
        XCTAssertEqual(running.progressPhase, .glosses)
        runner.cancel(id)
        let item = try await waitFor(id, in: runner) { $0.stage == .cancelled || $0.stage == .done }
        XCTAssertEqual(item.stage, .cancelled)
        XCTAssertNil(GlossStage.completedSidecar(
            forTranslatedSubtitle: directory.appendingPathComponent("video.local-asr.en.zh.srt")
        ))
    }

    // MARK: After a force quit

    func testAResumedRunDoesNotPayForGlossesAgainOnItsOwn() async throws {
        let fake = FakeGlosses()
        let runner = makeRunner(glosses: fake)
        let record = try interruptedRecord()

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertFalse(item.partialFailure)
        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.Glosses.noteResumeSkipped))
        XCTAssertEqual(fake.pick.calls.count + fake.search.calls.count, 0, "They may have been asked for, and paid, before the force quit")
    }

    func testAResumedRunAsksAgainWhenTheCallerConfirmedPaidWork() async throws {
        let fake = FakeGlosses()
        let runner = makeRunner(glosses: fake)
        runner.confirmsScreenTextOnResume = true
        let record = try interruptedRecord()

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertNil(item.screenTextNote)
        XCTAssertEqual(fake.search.calls.count, 1)
        XCTAssertNotNil(GlossStage.completedSidecar(
            forTranslatedSubtitle: directory.appendingPathComponent("video.local-asr.en.zh.srt")
        ))
    }

    func testAResumedRunKeepsFinishedGlosses() async throws {
        let fake = FakeGlosses()
        let runner = makeRunner(glosses: fake)
        let record = try interruptedRecord()
        var document = ScreenTextDocument(targetLanguage: "zh-Hans")
        document.stages.glossed = .init(completedAt: Date())
        let sidecar = directory.appendingPathComponent("video.local-asr.en.zh.screen.json")
        try document.write(to: sidecar)

        XCTAssertTrue(runner.resume(record: record))
        let item = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertNil(item.screenTextNote)
        XCTAssertTrue(item.resultFiles.contains { $0.standardizedFileURL == sidecar.standardizedFileURL })
        XCTAssertEqual(fake.pick.calls.count + fake.search.calls.count, 0)
    }

    // MARK: What a task remembers

    func testTheTasksOwnChoiceIsKeptInItsJobRecord() throws {
        XCTAssertTrue(JobRecord.keptSettingsKeys.contains("glossesEnabled"))
        let record = try interruptedRecord()
        XCTAssertTrue(try XCTUnwrap(record.runSettings).glossesEnabled)
        XCTAssertFalse(try XCTUnwrap(record.runSettings).screenTextEnabled)

        // No new stage names: a build from before this feature reads the whole record.
        XCTAssertNil(JobRecord.PaidStage(rawValue: "glosses"))
        XCTAssertNil(JobRecord.Stage(rawValue: "glosses"))
    }

    func testThePhaseHasItsShareOfTheWork() {
        let with = TaskWorkPlan(shouldTranscode: false, shouldTranslate: true, shouldAnnotateGlosses: true, shouldBurn: true)
        XCTAssertEqual(with.phases.map(\.phase), [.download, .translate, .glosses, .burn])
        let both = TaskWorkPlan(
            shouldTranscode: false, shouldTranslate: true, shouldTranslateScreenText: true,
            shouldAnnotateGlosses: true, shouldBurn: true
        )
        XCTAssertEqual(both.phases.map(\.phase), [.download, .translate, .screenText, .glosses, .burn])
        let without = TaskWorkPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: true)
        XCTAssertEqual(without.phases.map(\.phase), [.download, .translate, .burn])
    }

    // MARK: What a download-time burn carries

    func testTheBurnOverlayComesFromWhatEachStepFinished() throws {
        let translated = try GlossFixtures.writeSubtitles(in: directory)
        let sidecar = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: translated)
        XCTAssertNil(PipelineRunner.downloadBurnOverlay(forTranslatedSubtitle: translated), "No file: nothing to add")

        let item = ScreenTextDocument.Item(
            id: "t1", start: 5, end: 10, box: ScreenTextBox(x: 0.1, y: 0.15, width: 0.3, height: 0.08),
            original: "EXIT ONLY", translation: "仅限出口", decision: .shown, reason: .important, importance: 3
        )
        let gloss = ScreenTextDocument.Gloss(
            id: "g1", term: "山姆·奥特曼", gloss: "OpenAI CEO", sources: ["https://example.org/altman"],
            cueKey: .init(index: 0, start: 0), verified: true
        )

        // The on-screen text was selected: an overlay with its texts.
        var selected = ScreenTextDocument(targetLanguage: "zh-Hans", items: [item])
        selected.stages.selected = .init(completedAt: Date())
        try selected.write(to: sidecar)
        let picture = try XCTUnwrap(PipelineRunner.downloadBurnOverlay(forTranslatedSubtitle: translated))
        XCTAssertEqual(picture.screenItems, [item])
        XCTAssertFalse(picture.hasGlosses)
        XCTAssertNil(
            PipelineRunner.downloadBurnOverlay(forTranslatedSubtitle: translated, includeScreenText: false, includeGlosses: true),
            "A task that only asked for glosses does not burn texts an earlier run left"
        )

        // Glosses only, no items at all: still an overlay.
        try FileManager.default.removeItem(at: sidecar)
        var glossed = ScreenTextDocument(targetLanguage: "zh-Hans", glosses: [gloss])
        glossed.stages.glossed = .init(completedAt: Date())
        try glossed.write(to: sidecar)
        let glosses = try XCTUnwrap(PipelineRunner.downloadBurnOverlay(forTranslatedSubtitle: translated))
        XCTAssertFalse(glosses.hasScreenText)
        XCTAssertEqual(glosses.glosses, [gloss])
        XCTAssertEqual(glosses.cues.count, GlossFixtures.cues.count)
        XCTAssertEqual(
            glosses.resolved(layout: SubtitleLayout(aspect: 16.0 / 9.0)).glossPlan.text(for: .init(index: 0, start: 0)),
            "山姆·奥特曼（OpenAI CEO）今天宣布了新计划"
        )
        XCTAssertNil(
            PipelineRunner.downloadBurnOverlay(forTranslatedSubtitle: translated, includeScreenText: true, includeGlosses: false)
        )

        // Neither step finished (an interrupted file): nothing.
        try FileManager.default.removeItem(at: sidecar)
        try ScreenTextDocument(targetLanguage: "zh-Hans", items: [item], glosses: [gloss]).write(to: sidecar)
        XCTAssertNil(PipelineRunner.downloadBurnOverlay(forTranslatedSubtitle: translated))

        // An unchecked gloss is never burned.
        try FileManager.default.removeItem(at: sidecar)
        var unchecked = gloss
        unchecked.verified = false
        var document = ScreenTextDocument(targetLanguage: "zh-Hans", glosses: [unchecked])
        document.stages.glossed = .init(completedAt: Date())
        try document.write(to: sidecar)
        XCTAssertNil(PipelineRunner.downloadBurnOverlay(forTranslatedSubtitle: translated))
    }

    // MARK: Fixtures

    private func makeRunner(
        glosses: FakeGlosses,
        burner: OverlayRecordingBurner = OverlayRecordingBurner(),
        translator: DocumentWritingTranslator = DocumentWritingTranslator()
    ) -> PipelineRunner {
        let runner = PipelineRunner(
            engine: GlossNoDownloadEngine(),
            makeTranslator: { _ in translator },
            makeBurner: { burner },
            needsHEVCRelabel: { _ in false }
        )
        runner.availableCapacity = { _ in nil }
        runner.glossStage = glosses.stage
        runner.screenTextStage = glosses.screenTextStage
        // A resumed record keeps no service address: it takes today's, like the app does.
        runner.retrySettingsRefresher = { task in
            var refreshed = task
            refreshed.translationBaseURL = "https://api.deepseek.com"
            refreshed.translationAuthToken = "test-token"
            return refreshed
        }
        return runner
    }

    private func request(name: String) -> DownloadRequest {
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        return DownloadRequest(
            url: "https://example.com/\(name)",
            videoID: "gloss-\(name)",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: directory,
            preferredTitle: name
        )
    }

    private func enqueue(
        in runner: PipelineRunner,
        mode: ChineseSubtitleMode,
        glosses: Bool,
        screenText: Bool = false,
        settings: AppSettings = GlossFixtures.settings(),
        name: String = "video"
    ) throws -> (UUID, URL) {
        let video = directory.appendingPathComponent("\(name).mp4")
        try Data().write(to: video)
        let subtitle = directory.appendingPathComponent("\(name).local-asr.en.srt")
        try ScreenTextPipelineTests.englishSubtitle.write(to: subtitle, atomically: true, encoding: .utf8)
        let request = request(name: name)
        var settings = settings
        settings.glossesEnabled = glosses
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

    /// A task with glosses on, killed after its (paid) translation was written: the video,
    /// the recognised subtitle, the translation and its document are on disk.
    private func interruptedRecord() throws -> JobRecord {
        let video = directory.appendingPathComponent("video.mp4")
        try Data("video".utf8).write(to: video)
        let subtitle = directory.appendingPathComponent("video.local-asr.en.srt")
        try ScreenTextPipelineTests.englishSubtitle.write(to: subtitle, atomically: true, encoding: .utf8)
        let translated = try GlossFixtures.writeSubtitles(in: directory, name: "video.local-asr.en.zh.srt")

        var runSettings = GlossFixtures.settings()
        runSettings.glossesEnabled = true
        XCTAssertTrue(PipelineRunner.translationCostsMoney(runSettings))

        let request = request(name: "video")
        let info = VideoInfo(
            sourceURL: request.url, videoID: request.videoID, title: "A title", durationText: "0:20",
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
}

// MARK: - Fakes

/// Both steps with made-up models: the gloss step, and an on-screen text step for the
/// runs that have both.
private final class FakeGlosses: @unchecked Sendable {
    let pick: GlossFakeTextSender
    let search: GlossFakeSearchSender
    let screenTextRecognitions = ScreenTextCounter()
    private let screenTextError: Error?

    init(
        pick: @escaping @Sendable (String) throws -> String = { _ in "1|山姆·奥特曼|人物\n2|英伟达|机构" },
        search: @escaping @Sendable (String) throws -> WebSearchModelReply = { _ in GlossFixtures.searchReply() },
        holdsSearchUntilCancelled: Bool = false,
        screenTextError: Error? = nil
    ) {
        self.pick = GlossFakeTextSender(reply: pick)
        self.search = GlossFakeSearchSender(reply: search)
        self.holds = holdsSearchUntilCancelled
        self.screenTextError = screenTextError
    }

    private let holds: Bool

    var stage: GlossStage {
        let send = search.send
        return GlossStage(
            pickSender: pick.send,
            searchSender: { [holds] settings, system, user, maxTokens in
                let reply = try await send(settings, system, user, maxTokens)
                if holds {
                    while !Task.isCancelled { try await Task.sleep(nanoseconds: 10_000_000) }
                    throw MoongateError.cancelled
                }
                return reply
            }
        )
    }

    var screenTextStage: ScreenTextStage {
        ScreenTextStage(
            recognise: { [self] _, _, _, _ in
                screenTextRecognitions.increment()
                if let screenTextError { throw screenTextError }
                return ScreenTextPipelineTests.recognition()
            },
            cachedRecognition: { _, _ in nil },
            sender: ScreenTextFakeSender { _ in "t1|3|仅限出口\nt2|0|" }.send
        )
    }
}

/// Writes the translated subtitle and the cue-by-cue document, as the real translator does.
private final class DocumentWritingTranslator: SubtitleTranslator, @unchecked Sendable {
    private let lock = NSLock()
    private var renaming: (from: String, to: String)?

    /// From now on the translation writes `from` as `to`, as another run of a model may.
    func rename(_ from: String, to: String) { lock.withLock { renaming = (from, to) } }

    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let output = try GlossFixtures.writeSubtitles(
            in: srtFile.deletingLastPathComponent(),
            name: srtFile.deletingPathExtension().appendingPathExtension("zh.srt").lastPathComponent
        )
        if let renaming = lock.withLock({ renaming }) {
            let srt = try String(contentsOf: output, encoding: .utf8)
            try srt.replacingOccurrences(of: renaming.from, with: renaming.to)
                .write(to: output, atomically: true, encoding: .utf8)
            let cues = GlossFixtures.cues.map { cue -> SubtitleDocument.Cue in
                var cue = cue
                cue.translation = cue.translation?.replacingOccurrences(of: renaming.from, with: renaming.to)
                return cue
            }
            try SubtitleDocument(targetLanguage: "zh-Hans", style: .translationOnly, cues: cues).encodedData()
                .write(to: SubtitleDocument.sidecarURL(forTranslatedSubtitle: output))
        }
        progress(1)
        return output
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Keeps what each burn was given to add to the picture.
private final class OverlayRecordingBurner: SubtitleBurner, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [BurnOverlay?] = []
    var overlays: [BurnOverlay?] { lock.withLock { seen } }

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
        try await burn(
            video: video, subtitle: subtitle, maxHeight: maxHeight, backend: backend, alwaysH264: alwaysH264,
            control: control, outputTag: outputTag, subtitleFontScale: subtitleFontScale,
            subtitleAlignment: subtitleAlignment, subtitleColorBGRHex: subtitleColorBGRHex,
            overlay: nil, progress: progress
        )
    }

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
        overlay: BurnOverlay?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        lock.withLock { seen.append(overlay) }
        let output = video.deletingPathExtension().appendingPathExtension("burned.mp4")
        try Data().write(to: output)
        progress(1)
        return output
    }
}

private struct GlossNoDownloadEngine: DownloadEngine {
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
