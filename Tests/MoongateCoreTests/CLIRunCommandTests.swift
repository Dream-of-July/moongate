import Foundation
@testable import MoongateCore
import XCTest

/// `moongate-cli run`: argument parsing, the dry-run plan, the paid-stage refusal, and real
/// runs through `PipelineRunner` into a temporary state directory. Nothing here reads or
/// writes the app's support directory, and no network is used.
@MainActor
final class CLIRunCommandTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var stateDirectory: URL { root.appendingPathComponent("state", isDirectory: true) }

    // MARK: - Parsing

    func testParsesALinkWithEveryOption() throws {
        let options = try CLIRunOptions.parse([
            "https://www.youtube.com/watch?v=abc", "--state-dir", "/tmp/s",
            "--choice", "burn", "--translate", "en", "--allow-paid", "--dry-run",
        ])
        XCTAssertEqual(options.source, .link("https://www.youtube.com/watch?v=abc"))
        XCTAssertEqual(options.stateDirectory.path, "/tmp/s")
        XCTAssertEqual(options.choice, .burn)
        XCTAssertEqual(options.translation, .target("en"))
        XCTAssertTrue(options.allowPaid)
        XCTAssertTrue(options.dryRun)
        XCTAssertNil(options.resumeJobID)
    }

    func testDefaultsAreVideoOnlyWithoutPaidStagesOrDryRun() throws {
        let options = try CLIRunOptions.parse(["https://example.com/v.mp4", "--state-dir", "/tmp/s"])
        XCTAssertEqual(options.choice, .video)
        XCTAssertEqual(options.translation, .none)
        XCTAssertFalse(options.allowPaid)
        XCTAssertFalse(options.dryRun)
    }

    func testSubtitlesFollowTheSettingsLanguageUnlessToldOtherwise() throws {
        let link = "https://example.com/v"
        XCTAssertEqual(try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "subtitles"]).translation, .settingsDefault)
        XCTAssertEqual(try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "subtitles", "--no-translate"]).translation, .none)
    }

    func testRelativeLocalFileAndStateDirectoryAreTakenFromTheCurrentDirectory() throws {
        let video = root.appendingPathComponent("clip.MOV")
        try Data("x".utf8).write(to: video)
        let options = try CLIRunOptions.parse(["clip.MOV", "--state-dir", "state"], currentDirectory: root)
        XCTAssertEqual(options.source, .localFile(video.standardizedFileURL))
        XCTAssertEqual(options.stateDirectory, stateDirectory.standardizedFileURL)
    }

    func testResumeTakesAJobIDAndNoSource() throws {
        let id = UUID()
        let options = try CLIRunOptions.parse(["--resume", id.uuidString, "--state-dir", "/s", "--allow-paid"])
        XCTAssertEqual(options.resumeJobID, id)
        XCTAssertNil(options.source)
        XCTAssertTrue(options.allowPaid)
    }

    func testRejectsMistakesWithAMessage() throws {
        let video = root.appendingPathComponent("clip.mp4")
        try Data("x".utf8).write(to: video)
        let cases: [[String]] = [
            ["https://example.com/v"],                                              // no --state-dir
            ["--state-dir", "/s"],                                                  // no source
            ["https://a.com/1", "https://a.com/2", "--state-dir", "/s"],            // two sources
            ["https://a.com/1", "--state-dir"],                                     // missing value
            ["https://a.com/1", "--state-dir", "--dry-run"],                        // flag as value
            ["https://a.com/1", "--state-dir", "/s", "--choice", "audio"],          // unknown choice
            ["https://a.com/1", "--state-dir", "/s", "--choice", "subtitles", "--translate", "en", "--no-translate"],
            ["https://a.com/1", "--state-dir", "/s", "--translate", "en"],          // video has nothing to translate
            ["https://a.com/1", "--state-dir", "/s", "--dry-run", "--dry-run"],     // duplicate
            ["https://a.com/1", "--state-dir", "/s", "--cookies", "x"],             // unknown option
            ["ftp://a.com/v.mp4", "--state-dir", "/s"],                             // other scheme
            [root.appendingPathComponent("missing.mp4").path, "--state-dir", "/s"], // no such file
            [root.appendingPathComponent("notes.txt").path, "--state-dir", "/s"],   // not a video
            ["--resume", "not-a-uuid", "--state-dir", "/s"],
            ["--resume", UUID().uuidString, video.path, "--state-dir", "/s"],
            ["--resume", UUID().uuidString, "--state-dir", "/s", "--choice", "burn"],
        ]
        for arguments in cases {
            XCTAssertThrowsError(try CLIRunOptions.parse(arguments, currentDirectory: root), "\(arguments)") { error in
                let message = (error as? CLIRunOptions.UsageError)?.message ?? ""
                XCTAssertFalse(message.isEmpty, "\(arguments)")
            }
        }
    }

    func testAnUnreadableLinkIsShownWithoutItsLogin() throws {
        XCTAssertThrowsError(try CLIRunOptions.parse(["rtmp://user:secret@host/live", "--state-dir", "/s"])) { error in
            XCTAssertFalse(String(describing: error).contains("secret"))
        }
    }

    // MARK: - Dry run

    func testDryRunPrintsThePlanAndWritesNothing() async throws {
        let options = try CLIRunOptions.parse([
            "https://user:pw@www.youtube.com/watch?v=abc&si=share", "--state-dir", stateDirectory.path,
            "--choice", "subtitles", "--translate", "zh-Hans", "--dry-run",
        ])
        let engine = CountingEngine()
        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))

        guard case .plan(let plan) = outcome else { return XCTFail("expected a plan, got \(outcome)") }
        XCTAssertEqual(plan.command, "run")
        XCTAssertEqual(plan.sourceKind, "link")
        XCTAssertEqual(plan.source, "https://www.youtube.com/watch?v=abc")
        XCTAssertEqual(plan.choice, .subtitles)
        XCTAssertEqual(plan.subtitleMode, ChineseSubtitleMode.srtOnly.rawValue)
        XCTAssertEqual(plan.translateTo, "zh-Hans")
        XCTAssertEqual(plan.recognition, "platformOrLocal")
        XCTAssertEqual(plan.componentsDirectory, stateDirectory.appendingPathComponent("components").path)
        XCTAssertEqual(plan.jobsFile, stateDirectory.appendingPathComponent("jobs.json").path)
        XCTAssertTrue(plan.steps.first?.hasPrefix("prepare yt-dlp and deno") == true, "\(plan.steps)")
        XCTAssertTrue(plan.steps.contains("read the link"))
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertFalse(outcome.json.contains("pw@"))
        XCTAssertEqual(engine.calls, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDirectory.path), "a dry run creates nothing")
    }

    func testDryRunOfAPlainVideoNeedsNoPaidStage() async throws {
        let video = try writePlaceholderVideo(named: "clip.mp4")
        let options = try CLIRunOptions.parse([video.path, "--state-dir", stateDirectory.path, "--dry-run"])
        guard case .plan(let plan) = await CLIRunCommand.execute(options, environment: environment()) else {
            return XCTFail("expected a plan")
        }
        XCTAssertEqual(plan.sourceKind, "localFile")
        XCTAssertEqual(plan.subtitleMode, ChineseSubtitleMode.off.rawValue)
        XCTAssertEqual(plan.recognition, "none")
        XCTAssertEqual(plan.paidStages, [])
        XCTAssertNil(plan.blocker)
        XCTAssertNil(plan.componentsDirectory, "a local file needs no download components")
    }

    func testPlanMapsEachChoiceToThePipelineMode() throws {
        let settings = appleTranslationSettings()
        func mode(_ choice: CLIRunChoice, _ translation: CLIRunOptions.Translation) -> String? {
            let options = CLIRunOptions(source: .link("https://a.com/v"), stateDirectory: stateDirectory,
                                        choice: choice, translation: translation)
            return CLIRunPlanner.plan(options: options, settings: settings,
                                      localRecognitionReady: false, cloudRecognitionConfigured: false).subtitleMode
        }
        XCTAssertEqual(mode(.video, .none), "off")
        XCTAssertEqual(mode(.subtitles, .target("en")), "srtOnly")
        XCTAssertEqual(mode(.subtitles, .none), "off")
        XCTAssertEqual(mode(.burn, .target("en")), "burnIn")
        XCTAssertEqual(mode(.burn, .none), "burnOriginal")
    }

    func testDryRunOfAnUnknownResumeSaysSo() async throws {
        let options = try CLIRunOptions.parse(["--resume", UUID().uuidString, "--state-dir", stateDirectory.path, "--dry-run"])
        guard case .summary(let summary) = await CLIRunCommand.execute(options, environment: environment()) else {
            return XCTFail("expected a summary")
        }
        XCTAssertEqual(summary.status, .notStarted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDirectory.path))
    }

    // MARK: - On-screen text

    func testScreenTextIsOffUnlessAsked() throws {
        let link = "https://example.com/v"
        XCTAssertFalse(try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "subtitles"]).screenText)
        XCTAssertTrue(try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "burn", "--screen-text"]).screenText)
    }

    func testScreenTextNeedsATranslation() throws {
        let link = "https://example.com/v"
        let mistakes: [[String]] = [
            [link, "--state-dir", "/s", "--screen-text"],
            [link, "--state-dir", "/s", "--choice", "video", "--screen-text"],
            [link, "--state-dir", "/s", "--choice", "subtitles", "--no-translate", "--screen-text"],
            ["--resume", UUID().uuidString, "--state-dir", "/s", "--screen-text"],
        ]
        for arguments in mistakes {
            XCTAssertThrowsError(try CLIRunOptions.parse(arguments), "\(arguments)") { error in
                XCTAssertTrue(error is CLIRunOptions.UsageError, "\(error)")
            }
        }
    }

    func testScreenTextWithAnLLMIsAPaidStageOfItsOwn() throws {
        var options = CLIRunOptions(source: .link("https://a.com/v"), stateDirectory: stateDirectory,
                                    choice: .burn, translation: .target("zh-Hans"), screenText: true)
        let refused = CLIRunPlanner.plan(options: options, settings: llmTranslationSettings(token: ""),
                                         localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(refused.paidStages, ["translation", "screenText"])
        XCTAssertEqual(refused.blocker, .paidStageNotAllowed)
        let step = try XCTUnwrap(refused.steps.firstIndex { $0.contains("text in the picture") })
        XCTAssertTrue(refused.steps[step].hasSuffix("(paid)"))
        XCTAssertGreaterThan(step, try XCTUnwrap(refused.steps.firstIndex { $0.hasPrefix("translate into") }))
        XCTAssertLessThan(step, try XCTUnwrap(refused.steps.firstIndex(of: "burn the subtitles into the video")))

        options.allowPaid = true
        let allowed = CLIRunPlanner.plan(options: options, settings: llmTranslationSettings(token: ""),
                                         localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(allowed.paidStages, ["translation", "screenText"])
        XCTAssertNil(allowed.blocker)

        options.screenText = false
        let without = CLIRunPlanner.plan(options: options, settings: llmTranslationSettings(token: ""),
                                         localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(without.paidStages, ["translation"])
        XCTAssertFalse(without.steps.contains { $0.contains("text in the picture") })
    }

    func testDryRunShowsTheScreenTextStepAndRunsNothing() async throws {
        try writeStateSettings(llmTranslationSettings(token: "sk-plaintext-in-file"))
        let options = try CLIRunOptions.parse([
            "https://example.com/v", "--state-dir", stateDirectory.path, "--choice", "subtitles",
            "--translate", "zh-Hans", "--screen-text", "--dry-run",
        ])
        let engine = CountingEngine()
        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))

        guard case .plan(let plan) = outcome else { return XCTFail("expected a plan, got \(outcome)") }
        XCTAssertTrue(plan.steps.contains { $0.contains("text in the picture") }, "\(plan.steps)")
        XCTAssertTrue(plan.paidStages.contains(CLIRunPlanner.screenTextPaidStage))
        XCTAssertTrue(outcome.json.contains("screenText"))
        XCTAssertEqual(engine.calls, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDirectory.appendingPathComponent("jobs.json").path))
    }

    func testScreenTextIsRefusedWithoutAllowPaid() async throws {
        try writeStateSettings(llmTranslationSettings(token: "sk-plaintext-in-file"))
        let options = try CLIRunOptions.parse([
            "https://example.com/v", "--state-dir", stateDirectory.path, "--choice", "subtitles",
            "--translate", "zh-Hans", "--screen-text",
        ])
        let engine = CountingEngine()
        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))

        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .refused)
        XCTAssertEqual(summary.paidStages, ["translation", "screenText"])
        XCTAssertEqual(engine.calls, 0)
    }

    /// The only case where the on-screen text is the sole paid step: the translation is on
    /// disk, the on-screen text never finished.
    func testResumingWithOnlyTheOnScreenTextLeftStillNeedsAllowPaid() async throws {
        let (record, translated) = try await writeRecordWithTranslationDone(screenText: true)
        let options = try CLIRunOptions.parse(["--resume", record.id.uuidString, "--state-dir", stateDirectory.path])

        let plan = CLIRunPlanner.plan(
            options: options, settings: llmTranslationSettings(token: ""),
            localRecognitionReady: false, cloudRecognitionConfigured: false, resumedRecord: record
        )
        XCTAssertEqual(plan.paidStages, [CLIRunPlanner.screenTextPaidStage])
        XCTAssertEqual(plan.blocker, .paidStageNotAllowed)
        XCTAssertTrue(plan.steps.contains { $0.contains("text in the picture") }, "\(plan.steps)")

        // And the command refuses it, running nothing.
        let fake = ScreenTextFakeSender { _ in "t1|3|仅限出口" }
        var refusing = environment()
        refusing.screenTextStage = Self.screenTextStage(sender: fake, hasCache: true)
        let outcome = await CLIRunCommand.execute(options, environment: refusing)
        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .refused)
        XCTAssertEqual(summary.paidStages, [CLIRunPlanner.screenTextPaidStage])
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertEqual(fake.calls.count, 0)

        // Once the on-screen text is finished, nothing paid is left.
        var document = ScreenTextDocument(targetLanguage: "zh-Hans")
        document.stages.selected = .init(completedAt: Date())
        try document.write(to: ScreenTextDocument.sidecarURL(forTranslatedSubtitle: translated))
        let finished = CLIRunPlanner.plan(
            options: options, settings: llmTranslationSettings(token: ""),
            localRecognitionReady: false, cloudRecognitionConfigured: false, resumedRecord: record
        )
        XCTAssertEqual(finished.paidStages, [])
        XCTAssertNil(finished.blocker)
        XCTAssertFalse(finished.steps.contains { $0.contains("text in the picture") })
    }

    func testAResumeWithoutTheOptionNeverPlansTheOnScreenText() async throws {
        let (record, _) = try await writeRecordWithTranslationDone(screenText: false)
        let options = try CLIRunOptions.parse(["--resume", record.id.uuidString, "--state-dir", stateDirectory.path])
        let plan = CLIRunPlanner.plan(
            options: options, settings: llmTranslationSettings(token: ""),
            localRecognitionReady: false, cloudRecognitionConfigured: false, resumedRecord: record
        )
        XCTAssertEqual(plan.paidStages, [])
        XCTAssertNil(plan.blocker)
    }

    /// `--resume --allow-paid` is the person's word that the model may be asked again,
    /// even though the picture was read before the force quit.
    func testResumeWithAllowPaidAsksTheModelAboutTheOnScreenTextAgain() async throws {
        let (record, translated) = try await writeRecordWithTranslationDone(screenText: true)
        let options = try CLIRunOptions.parse([
            "--resume", record.id.uuidString, "--state-dir", stateDirectory.path, "--allow-paid",
        ])
        let fake = ScreenTextFakeSender { _ in "t1|3|仅限出口" }
        var allowing = environment()
        allowing.screenTextStage = Self.screenTextStage(sender: fake, hasCache: true)

        let outcome = try await executeWithin(options, environment: allowing)

        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .done, summary.message ?? "")
        XCTAssertEqual(fake.calls.count, 1)
        XCTAssertNotNil(ScreenTextStage.completedSidecar(forTranslatedSubtitle: translated))
    }

    // MARK: - Term glosses

    func testGlossesAreOffUnlessAskedAndNeedATranslation() throws {
        let link = "https://example.com/v"
        XCTAssertFalse(try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "subtitles"]).glosses)
        let asked = try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "burn", "--glosses"])
        XCTAssertTrue(asked.glosses)
        XCTAssertFalse(asked.screenText, "Either can be on alone")
        let both = try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "burn", "--glosses", "--screen-text"])
        XCTAssertTrue(both.glosses && both.screenText)

        let mistakes: [[String]] = [
            [link, "--state-dir", "/s", "--glosses"],
            [link, "--state-dir", "/s", "--choice", "video", "--glosses"],
            [link, "--state-dir", "/s", "--choice", "subtitles", "--no-translate", "--glosses"],
            [link, "--state-dir", "/s", "--choice", "burn", "--glosses", "--glosses"],
            ["--resume", UUID().uuidString, "--state-dir", "/s", "--glosses"],
        ]
        for arguments in mistakes {
            XCTAssertThrowsError(try CLIRunOptions.parse(arguments), "\(arguments)") { error in
                XCTAssertTrue(error is CLIRunOptions.UsageError, "\(error)")
            }
        }
    }

    func testGlossesWithDeepSeekAreAPaidStageOfTheirOwn() throws {
        var options = CLIRunOptions(source: .link("https://a.com/v"), stateDirectory: stateDirectory,
                                    choice: .burn, translation: .target("zh-Hans"), glosses: true)
        let refused = CLIRunPlanner.plan(options: options, settings: deepSeekSettings(token: ""),
                                         localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(refused.paidStages, ["translation", "glosses"])
        XCTAssertEqual(refused.blocker, .paidStageNotAllowed)
        XCTAssertTrue(refused.blockerMessage?.contains("glosses") == true)
        let step = try XCTUnwrap(refused.steps.firstIndex { $0.contains("terms to gloss") })
        XCTAssertTrue(refused.steps[step].hasSuffix("(paid)"))
        XCTAssertGreaterThan(step, try XCTUnwrap(refused.steps.firstIndex { $0.hasPrefix("translate into") }))
        XCTAssertLessThan(step, try XCTUnwrap(refused.steps.firstIndex(of: "burn the subtitles into the video")))

        options.allowPaid = true
        let allowed = CLIRunPlanner.plan(options: options, settings: deepSeekSettings(token: ""),
                                         localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(allowed.paidStages, ["translation", "glosses"])
        XCTAssertNil(allowed.blocker)

        options.screenText = true
        let both = CLIRunPlanner.plan(options: options, settings: deepSeekSettings(token: ""),
                                      localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(both.paidStages, ["translation", "screenText", "glosses"], "After the on-screen text, before the burn")

        options.screenText = false
        options.glosses = false
        let without = CLIRunPlanner.plan(options: options, settings: deepSeekSettings(token: ""),
                                         localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(without.paidStages, ["translation"])
        XCTAssertFalse(without.steps.contains { $0.contains("gloss") })
    }

    func testGlossesWithAnotherServiceAreSkippedInThePlan() throws {
        var options = CLIRunOptions(source: .link("https://a.com/v"), stateDirectory: stateDirectory,
                                    choice: .subtitles, translation: .target("zh-Hans"), glosses: true)
        options.allowPaid = true
        let plan = CLIRunPlanner.plan(options: options, settings: llmTranslationSettings(token: ""),
                                      localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(plan.paidStages, ["translation"], "Nothing is paid for a step that will not run")
        XCTAssertTrue(plan.steps.contains("skip the term glosses: they need DeepSeek's official service"), "\(plan.steps)")
    }

    func testDryRunShowsTheGlossStepAndRunsNothing() async throws {
        try writeStateSettings(deepSeekSettings(token: "sk-plaintext-in-file"))
        let options = try CLIRunOptions.parse([
            "https://example.com/v", "--state-dir", stateDirectory.path, "--choice", "subtitles",
            "--translate", "zh-Hans", "--glosses", "--dry-run",
        ])
        let engine = CountingEngine()
        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))

        guard case .plan(let plan) = outcome else { return XCTFail("expected a plan, got \(outcome)") }
        XCTAssertTrue(plan.steps.contains { $0.contains("terms to gloss") }, "\(plan.steps)")
        XCTAssertTrue(plan.paidStages.contains(CLIRunPlanner.glossesPaidStage))
        XCTAssertTrue(outcome.json.contains("glosses"))
        XCTAssertEqual(engine.calls, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDirectory.appendingPathComponent("jobs.json").path))
    }

    func testGlossesAreRefusedWithoutAllowPaid() async throws {
        try writeStateSettings(deepSeekSettings(token: "sk-plaintext-in-file"))
        let options = try CLIRunOptions.parse([
            "https://example.com/v", "--state-dir", stateDirectory.path, "--choice", "subtitles",
            "--translate", "zh-Hans", "--glosses",
        ])
        let engine = CountingEngine()
        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))

        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .refused)
        XCTAssertEqual(summary.paidStages, ["translation", "glosses"])
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertEqual(engine.calls, 0)
    }

    /// The translation is on disk, the glosses never finished: they are the only paid step left.
    func testResumingWithOnlyTheGlossesLeftStillNeedsAllowPaid() async throws {
        try writeStateSettings(deepSeekSettings(token: "sk-plaintext-in-file"))
        let (record, translated) = try await writeRecordWithTranslationDone(
            screenText: false, glosses: true, settings: deepSeekSettings(token: "")
        )
        let options = try CLIRunOptions.parse(["--resume", record.id.uuidString, "--state-dir", stateDirectory.path])

        let plan = CLIRunPlanner.plan(
            options: options, settings: deepSeekSettings(token: ""),
            localRecognitionReady: false, cloudRecognitionConfigured: false, resumedRecord: record
        )
        XCTAssertEqual(plan.paidStages, [CLIRunPlanner.glossesPaidStage])
        XCTAssertEqual(plan.blocker, .paidStageNotAllowed)

        // And the command refuses it, asking nothing.
        let pick = GlossFakeTextSender { _ in "1|山姆·奥特曼|人物" }
        let search = GlossFakeSearchSender { _ in GlossFixtures.searchReply() }
        var refusing = environment()
        refusing.glossStage = GlossStage(pickSender: pick.send, searchSender: search.send)
        let outcome = await CLIRunCommand.execute(options, environment: refusing)
        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .refused)
        XCTAssertEqual(summary.paidStages, [CLIRunPlanner.glossesPaidStage])
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertEqual(pick.calls.count + search.calls.count, 0)

        // The service was switched away from DeepSeek since: the step will be skipped, nothing is paid.
        let switched = CLIRunPlanner.plan(
            options: options, settings: llmTranslationSettings(token: ""),
            localRecognitionReady: false, cloudRecognitionConfigured: false, resumedRecord: record
        )
        XCTAssertEqual(switched.paidStages, [])

        // Once the glosses are finished, nothing paid is left.
        var document = ScreenTextDocument(targetLanguage: "zh-Hans")
        document.stages.glossed = .init(completedAt: Date())
        try document.write(to: ScreenTextDocument.sidecarURL(forTranslatedSubtitle: translated))
        let finished = CLIRunPlanner.plan(
            options: options, settings: deepSeekSettings(token: ""),
            localRecognitionReady: false, cloudRecognitionConfigured: false, resumedRecord: record
        )
        XCTAssertEqual(finished.paidStages, [])
        XCTAssertNil(finished.blocker)
        XCTAssertFalse(finished.steps.contains { $0.contains("gloss") })
    }

    /// `--resume --allow-paid` is the person's word that the glosses may be asked for (again).
    func testResumeWithAllowPaidMakesTheGlosses() async throws {
        try writeStateSettings(deepSeekSettings(token: "sk-plaintext-in-file"))
        let (record, translated) = try await writeRecordWithTranslationDone(
            screenText: false, glosses: true, settings: deepSeekSettings(token: "")
        )
        let options = try CLIRunOptions.parse([
            "--resume", record.id.uuidString, "--state-dir", stateDirectory.path, "--allow-paid",
        ])
        let pick = GlossFakeTextSender { _ in "1|山姆·奥特曼|人物" }
        let search = GlossFakeSearchSender { _ in GlossFixtures.searchReply() }
        var allowing = environment()
        allowing.glossStage = GlossStage(pickSender: pick.send, searchSender: search.send)

        let outcome = try await executeWithin(options, environment: allowing)

        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .done, summary.message ?? "")
        XCTAssertEqual(pick.calls.count, 1)
        XCTAssertEqual(search.calls.count, 1)
        XCTAssertEqual(search.calls.first?.baseURL, "https://api.deepseek.com")
        let sidecar = try XCTUnwrap(GlossStage.completedSidecar(forTranslatedSubtitle: translated))
        XCTAssertEqual(ScreenTextDocument.load(from: sidecar)?.glosses.map(\.term), ["山姆·奥特曼"])
    }

    // MARK: - Paid stages

    func testLLMTranslationIsRefusedWithoutAllowPaid() async throws {
        try writeStateSettings(llmTranslationSettings(token: "sk-plaintext-in-file"))
        let options = try CLIRunOptions.parse([
            "https://example.com/v", "--state-dir", stateDirectory.path, "--choice", "subtitles", "--translate", "zh-Hans",
        ])
        let engine = CountingEngine()
        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))

        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .refused)
        XCTAssertEqual(summary.paidStages, [JobRecord.PaidStage.translation.rawValue])
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertEqual(engine.calls, 0, "nothing is read or downloaded")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDirectory.appendingPathComponent("jobs.json").path))
        XCTAssertFalse(outcome.json.contains("sk-plaintext"))
    }

    func testAllowPaidLiftsTheRefusalInThePlan() throws {
        let options = CLIRunOptions(source: .link("https://a.com/v"), stateDirectory: stateDirectory,
                                    choice: .burn, translation: .target("zh-Hans"), allowPaid: true)
        let plan = CLIRunPlanner.plan(options: options, settings: llmTranslationSettings(token: ""),
                                      localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(plan.paidStages, ["translation"])
        XCTAssertNil(plan.blocker)
        XCTAssertTrue(plan.steps.contains("burn the subtitles into the video"))
    }

    func testAppleTranslationIsNotAPaidStage() throws {
        let options = CLIRunOptions(source: .link("https://a.com/v"), stateDirectory: stateDirectory,
                                    choice: .subtitles, translation: .target("zh-Hans"))
        let plan = CLIRunPlanner.plan(options: options, settings: appleTranslationSettings(),
                                      localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(plan.paidStages, [])
        XCTAssertNil(plan.blocker)
    }

    func testCloudRecognitionOfALocalFileIsRefusedWithoutAllowPaid() throws {
        let video = try writePlaceholderVideo(named: "talk.mp4")
        let options = CLIRunOptions(source: .localFile(video), stateDirectory: stateDirectory,
                                    choice: .subtitles, translation: .none)
        let refused = CLIRunPlanner.plan(options: options, settings: appleTranslationSettings(),
                                         localRecognitionReady: false, cloudRecognitionConfigured: true)
        XCTAssertEqual(refused.recognition, "cloud")
        XCTAssertEqual(refused.paidStages, ["cloudRecognition"])
        XCTAssertEqual(refused.blocker, .paidStageNotAllowed)

        let local = CLIRunPlanner.plan(options: options, settings: appleTranslationSettings(),
                                       localRecognitionReady: true, cloudRecognitionConfigured: true)
        XCTAssertEqual(local.recognition, "local", "this Mac first, like the app's import")
        XCTAssertNil(local.blocker)

        let none = CLIRunPlanner.plan(options: options, settings: appleTranslationSettings(),
                                      localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(none.blocker, .recognitionUnavailable)
    }

    func testStateSettingsNeverCarryTokensAndStoredOnesAreOnlyRead() throws {
        try writeStateSettings(llmTranslationSettings(token: "sk-plaintext-in-file"))
        let before = try Data(contentsOf: stateDirectory.appendingPathComponent("settings.json"))
        let loaded = try AppSettings.cliRunSettings(in: CLIStateLayout(root: stateDirectory))
        XCTAssertEqual(loaded.translationAuthToken, "")
        XCTAssertEqual(loaded.translationEngine, .anthropicCompatible)
        XCTAssertEqual(try Data(contentsOf: stateDirectory.appendingPathComponent("settings.json")), before,
                       "the file is never rewritten")

        let store = InMemoryCredentialStore()
        try store.set(AppSettings.translationTokenKey, "sk-from-keychain")
        XCTAssertEqual(loaded.withStoredCredentials(store).translationAuthToken, "sk-from-keychain")
    }

    func testADamagedStateSettingsFileStopsTheRunAndStaysAsItIs() async throws {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let file = stateDirectory.appendingPathComponent("settings.json")
        try Data("{not json".utf8).write(to: file)
        let options = CLIRunOptions(source: .link("https://a.com/v"), stateDirectory: stateDirectory)
        guard case .summary(let summary) = await CLIRunCommand.execute(options, environment: environment()) else {
            return XCTFail("expected a summary")
        }
        XCTAssertEqual(summary.status, .failed)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "{not json")
    }

    // MARK: - Real runs

    func testEndToEndRunOfAGeneratedLocalVideo() async throws {
        let ffmpeg = try XCTUnwrap(
            FFmpegBurner.locateAnyFFmpeg() ?? { throw XCTSkip("needs ffmpeg (Homebrew) to generate a test video") }()
        )
        let video = root.appendingPathComponent("Generated clip.mp4")
        try await generateVideo(with: ffmpeg, to: video)
        let original = try Data(contentsOf: video)

        let options = try CLIRunOptions.parse([
            video.path, "--state-dir", stateDirectory.path, "--no-translate", "--choice", "video",
        ])
        let lines = LineCollector()
        let engine = CountingEngine()
        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine, lines: lines))

        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .done, summary.message ?? "")
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertEqual(summary.title, "Generated clip")
        XCTAssertNotNil(summary.jobID.flatMap(UUID.init(uuidString:)))
        let output = try XCTUnwrap(summary.files.first)
        XCTAssertEqual(summary.files.count, 1)
        XCTAssertTrue(output.hasPrefix(stateDirectory.appendingPathComponent("downloads").path), output)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: output)), original)
        XCTAssertEqual(try Data(contentsOf: video), original, "the person's file is never changed")
        XCTAssertEqual(engine.calls, 0, "a local file is never downloaded")
        XCTAssertTrue(lines.lines.contains { $0.hasPrefix("done") }, "\(lines.lines)")
        XCTAssertEqual(Set(lines.lines).count, lines.lines.count, "one line per change")

        // The finished job leaves no record behind, so the state directory is ready for the next run.
        let records = await JobStore(directory: stateDirectory).load().records
        XCTAssertEqual(records, [])
        let json = outcome.json
        let decoded = try JSONDecoder().decode(CLIRunSummary.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, summary)
    }

    func testEndToEndRunOfALinkThroughAFakeEngine() async throws {
        let ffmpeg = try XCTUnwrap(
            FFmpegBurner.locateAnyFFmpeg() ?? { throw XCTSkip("needs ffmpeg (Homebrew) to generate a test video") }()
        )
        let source = root.appendingPathComponent("source.mp4")
        try await generateVideo(with: ffmpeg, to: source)
        let engine = FileEngine(video: source)
        let options = try CLIRunOptions.parse(["https://example.com/watch/1", "--state-dir", stateDirectory.path])

        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))

        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .done, summary.message ?? "")
        XCTAssertEqual(summary.title, "Example title")
        let downloaded = try XCTUnwrap(engine.requests.first)
        XCTAssertEqual(downloaded.destinationDirectory.standardizedFileURL,
                       stateDirectory.appendingPathComponent("downloads/Example title", isDirectory: true).standardizedFileURL)
        XCTAssertEqual(downloaded.subtitleTracks, [], "video only")
        XCTAssertEqual(summary.files, [downloaded.destinationDirectory.appendingPathComponent("Example title [vid1].mp4").path])
    }

    /// The automatic 4K choice still gets the disk-space check the exact tier had:
    /// a tier no disk can hold fails before anything is downloaded.
    func testAnAutomatic4KLinkRunStillChecksDiskSpaceFirst() async throws {
        let tier = YtDlpEngine.videoTierFormatSelector(height: 2160)
        let engine = FileEngine(
            video: root.appendingPathComponent("unused.mp4"),
            formats: [FormatChoice(id: tier, label: "2160p", estimatedBytes: 1_000_000_000_000_000_000)]
        )
        let options = try CLIRunOptions.parse(["https://example.com/watch/1", "--state-dir", stateDirectory.path])

        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))

        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .failed, summary.message ?? "")
        XCTAssertEqual(summary.failureKind, FailureKind.diskFull.rawValue, summary.message ?? "")
        XCTAssertTrue(engine.requests.isEmpty, "nothing is downloaded")
        // Merged video and audio: 2.2 times the estimate, as for the exact tier.
        let required = ByteCountFormatter.string(fromByteCount: 2_200_000_000_000_000_000, countStyle: .file)
        XCTAssertTrue(summary.message?.contains(required) == true, summary.message ?? "")
    }

    func testAnAutomatic4KLinkRunWithoutASizeDownloadsUnchecked() async throws {
        let ffmpeg = try XCTUnwrap(
            FFmpegBurner.locateAnyFFmpeg() ?? { throw XCTSkip("needs ffmpeg (Homebrew) to generate a test video") }()
        )
        let source = root.appendingPathComponent("source.mp4")
        try await generateVideo(with: ffmpeg, to: source)
        let tier = YtDlpEngine.videoTierFormatSelector(height: 2160)
        let engine = FileEngine(video: source, formats: [FormatChoice(id: tier, label: "2160p")])
        let options = try CLIRunOptions.parse(["https://example.com/watch/1", "--state-dir", stateDirectory.path])

        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))

        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        let downloaded = try XCTUnwrap(engine.requests.first, summary.message ?? "")
        XCTAssertNotEqual(downloaded.formatID, tier)
        XCTAssertNotNil(DownloadResolution(identifier: downloaded.formatID))
    }

    // MARK: - Recorded jobs

    func testAFreshRunDoesNotOverwriteAnUnfinishedJob() async throws {
        let record = try await writeUnfinishedDownloadRecord()
        let video = try writePlaceholderVideo(named: "clip.mp4")
        let engine = CountingEngine()
        let options = CLIRunOptions(source: .localFile(video), stateDirectory: stateDirectory)

        guard case .summary(let summary) = await CLIRunCommand.execute(options, environment: environment(engine: engine)) else {
            return XCTFail("expected a summary")
        }
        XCTAssertEqual(summary.status, .notStarted)
        XCTAssertTrue(summary.message?.contains(record.id.uuidString) == true, summary.message ?? "")
        XCTAssertEqual(CLIJobFile.readRecords(at: stateDirectory.appendingPathComponent("jobs.json")).map(\.id), [record.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDirectory.appendingPathComponent("downloads").path))
    }

    func testDryRunOfAResumeShowsWhatIsLeft() async throws {
        let record = try await writeUnfinishedDownloadRecord()
        let options = try CLIRunOptions.parse(["--resume", record.id.uuidString, "--state-dir", stateDirectory.path, "--dry-run"])
        guard case .plan(let plan) = await CLIRunCommand.execute(options, environment: environment()) else {
            return XCTFail("expected a plan")
        }
        XCTAssertEqual(plan.command, "resume")
        XCTAssertEqual(plan.jobID, record.id.uuidString)
        XCTAssertEqual(plan.sourceKind, "link")
        XCTAssertEqual(plan.subtitleMode, ChineseSubtitleMode.burnIn.rawValue)
        XCTAssertTrue(plan.steps.contains("continue the download"), "\(plan.steps)")
        XCTAssertEqual(plan.paidStages, ["translation"])
        XCTAssertEqual(plan.blocker, .paidStageNotAllowed)
    }

    func testResumingAPaidJobIsRefusedWithoutAllowPaidAndKeepsItsRecord() async throws {
        let record = try await writeUnfinishedDownloadRecord()
        let engine = CountingEngine()
        let options = try CLIRunOptions.parse(["--resume", record.id.uuidString, "--state-dir", stateDirectory.path])
        let outcome = await CLIRunCommand.execute(options, environment: environment(engine: engine))
        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .refused)
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertEqual(engine.calls, 0)
        XCTAssertEqual(CLIJobFile.readRecords(at: stateDirectory.appendingPathComponent("jobs.json")).map(\.id), [record.id])
    }

    func testResumeFinishesAForceQuitJobFromItsRecord() async throws {
        let folder = stateDirectory.appendingPathComponent("downloads/clip", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("clip.mp4")
        try Data("video bytes".utf8).write(to: video)
        let source = "moongate-library://\(UUID().uuidString)"
        let request = DownloadRequest(
            url: source, videoID: "library-1", formatID: "best",
            subtitleLangs: [], autoSubtitleLangs: [],
            destinationDirectory: folder, preferredTitle: "clip", outputFormat: .original
        )
        let info = VideoInfo(sourceURL: source, videoID: "library-1", title: "clip", durationText: nil,
                             thumbnailURL: nil, uploader: nil,
                             formats: [FormatChoice(id: "best", label: "Best")], subtitles: [])
        let plan = QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false)
        let item = PipelineItem(
            id: UUID(), libraryItemID: UUID(), libraryVersionID: UUID(),
            title: "clip", thumbnailURL: nil, info: info, request: request,
            chineseMode: .off, settings: AppSettings(),
            stage: .downloading, progress: nil, overallProgress: nil, speedText: nil,
            remainingSeconds: nil, progressPhase: nil,
            progressPlan: plan, workPlan: TaskWorkPlan(queuePlan: plan),
            statusText: nil, resultFiles: [video], isPaused: false,
            control: TaskControlToken(), skipDownloadWhenStarted: true, task: Task {}
        )
        let record = try XCTUnwrap(JobRecord(item: item))
        _ = try await JobStore(directory: stateDirectory).replaceAll([record])

        let options = try CLIRunOptions.parse(["--resume", record.id.uuidString, "--state-dir", stateDirectory.path])
        let engine = CountingEngine()
        guard case .summary(let summary) = await CLIRunCommand.execute(options, environment: environment(engine: engine)) else {
            return XCTFail("expected a summary")
        }
        XCTAssertEqual(summary.status, .done, summary.message ?? "")
        XCTAssertEqual(summary.jobID, record.id.uuidString)
        XCTAssertEqual(summary.files, [video.path])
        XCTAssertEqual(engine.calls, 0, "the video is there: nothing is downloaded again")
        XCTAssertEqual(CLIJobFile.readRecords(at: stateDirectory.appendingPathComponent("jobs.json")), [],
                       "a finished job drops out of jobs.json")
    }

    func testAResumedJobThatCannotStartKeepsItsRecord() async throws {
        // A local file with cloud recognition, force-quit; resumed with --allow-paid while
        // there is no cloud token, so the runner refuses to start it.
        let record = try await writeCloudRecognitionRecord(awaitingConfirmation: false)
        let options = try CLIRunOptions.parse([
            "--resume", record.id.uuidString, "--state-dir", stateDirectory.path, "--allow-paid",
        ])
        let outcome = try await executeWithin(options, environment: environment())
        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .notStarted)
        XCTAssertEqual(summary.jobID, record.id.uuidString)
        XCTAssertTrue(summary.message?.contains("--resume \(record.id.uuidString)") == true, summary.message ?? "")
        XCTAssertEqual(CLIJobFile.readRecords(at: stateDirectory.appendingPathComponent("jobs.json")), [record],
                       "the record stays, so the same --resume works once the token is there")
    }

    func testContinuingAWaitingJobThatCannotStartEndsAndKeepsItsRecord() async throws {
        // It already waits before its paid cloud recognition; --allow-paid continues it and
        // the runner refuses (no token). The run used to poll forever here.
        let record = try await writeCloudRecognitionRecord(awaitingConfirmation: true)
        XCTAssertEqual(record.stage, .awaitingConfirmation)
        let options = try CLIRunOptions.parse([
            "--resume", record.id.uuidString, "--state-dir", stateDirectory.path, "--allow-paid",
        ])
        let outcome = try await executeWithin(options, environment: environment())
        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .notStarted, summary.message ?? "")
        XCTAssertEqual(outcome.exitCode, 1)
        let kept = CLIJobFile.readRecords(at: stateDirectory.appendingPathComponent("jobs.json"))
        XCTAssertEqual(kept.map(\.id), [record.id])
        XCTAssertEqual(kept.first?.stage, .awaitingConfirmation, "it still waits for Continue")
    }

    // MARK: - Ctrl-C

    func testCtrlCCancelsTheRunningStageAndEndsWithACancelledSummary() async throws {
        let engine = BlockingEngine()
        let slot = InterruptSlot()
        var env = environment(engine: engine)
        env.installInterruptHandler = { slot.action = $0 }
        let options = try CLIRunOptions.parse(["https://example.com/watch/1", "--state-dir", stateDirectory.path])

        let run = Task { await CLIRunCommand.execute(options, environment: env) }
        let deadline = Date().addingTimeInterval(20)
        while !engine.started, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(engine.started, "the download should have begun")
        let action = try XCTUnwrap(slot.action, "the run installs a Ctrl-C action")
        action()

        let outcome = try await awaitWithin(run)
        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .cancelled, summary.message ?? "")
        XCTAssertEqual(outcome.exitCode, 130)
        XCTAssertTrue(engine.sawCancel, "the download (and its child process) was told to stop")
        XCTAssertEqual(CLIJobFile.readRecords(at: stateDirectory.appendingPathComponent("jobs.json")), [],
                       "a cancelled job keeps no record, like a quit in the app")
    }

    func testCtrlCBeforeTheTaskExistsCancelsIt() async throws {
        let engine = BlockingEngine()
        var env = environment(engine: engine)
        env.installInterruptHandler = { action in action() }
        let options = try CLIRunOptions.parse(["https://example.com/watch/1", "--state-dir", stateDirectory.path])
        let outcome = try await executeWithin(options, environment: env)
        guard case .summary(let summary) = outcome else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.status, .cancelled, summary.message ?? "")
        XCTAssertEqual(CLIJobFile.readRecords(at: stateDirectory.appendingPathComponent("jobs.json")), [])
    }

    // MARK: - Sign-ins

    func testALinkRunReadsSignInsOnlyFromTheStateDirectory() throws {
        let layout = CLIStateLayout(root: stateDirectory)
        let engine = CLIRunSession.defaultEngine(layout: layout)
        let url = "https://www.youtube.com/watch?v=abc"

        XCTAssertEqual(engine._testCookieArguments(for: url).args, [],
                       "no jar in the state directory: no --cookies at all, whatever the app has saved")

        try FileManager.default.createDirectory(at: layout.cookiesDirectory, withIntermediateDirectories: true)
        let jar = layout.cookiesDirectory.appendingPathComponent("youtube.txt")
        try Data("# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tSID\tstate-dir\n".utf8).write(to: jar)
        let cookie = engine._testCookieArguments(for: url)
        defer { cookie.cleanup() }
        XCTAssertEqual(cookie.args.first, "--cookies")
        let copy = try XCTUnwrap(cookie.args.last)
        XCTAssertNotEqual(copy, jar.path, "yt-dlp gets a private copy")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy)), try Data(contentsOf: jar))
        XCTAssertEqual(YtDlpEngine._testCookieFile(for: url, jars: .directory(layout.cookiesDirectory)), jar)
        XCTAssertEqual(YtDlpEngine._testCookieFile(for: url), AppSettings.siteCookieFileURL("youtube"),
                       "the app keeps its own jars")
    }

    /// A local file with cloud recognition, force-quit before recognition finished.
    private func writeCloudRecognitionRecord(awaitingConfirmation: Bool) async throws -> JobRecord {
        let folder = stateDirectory.appendingPathComponent("downloads/talk", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("talk.mp4")
        try Data("video bytes".utf8).write(to: video)
        let source = "moongate-library://\(UUID().uuidString)"
        let track = SubtitleChoice(languageCode: "auto", label: "Cloud", sourceKind: .cloudASR,
                                   provider: "library", variant: "import")
        let request = DownloadRequest(
            url: source, videoID: "library-2", formatID: "best",
            subtitleLangs: [], autoSubtitleLangs: [],
            subtitleTracks: [track], primarySubtitleTrackID: track.id,
            subtitleSourcePolicy: .cloudASR,
            destinationDirectory: folder, preferredTitle: "talk", outputFormat: .original
        )
        let info = VideoInfo(sourceURL: source, videoID: "library-2", title: "talk", durationText: nil,
                             thumbnailURL: nil, uploader: nil,
                             formats: [FormatChoice(id: "best", label: "Best")], subtitles: [track])
        var settings = AppSettings()
        settings.cloudASREnabled = true
        settings.cloudASRConsentAccepted = true
        let plan = QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false)
        var item = PipelineItem(
            id: UUID(), libraryItemID: UUID(), libraryVersionID: UUID(),
            title: "talk", thumbnailURL: nil, info: info, request: request,
            chineseMode: .srtOnly, settings: settings,
            stage: awaitingConfirmation ? .failed("waiting") : .translating,
            progress: nil, overallProgress: nil, speedText: nil,
            remainingSeconds: nil, progressPhase: nil,
            progressPlan: plan, workPlan: TaskWorkPlan(queuePlan: plan),
            statusText: nil, resultFiles: [video], isPaused: false,
            control: TaskControlToken(), skipDownloadWhenStarted: true,
            task: awaitingConfirmation ? nil : Task {}
        )
        if awaitingConfirmation { item.awaitingPaidConfirmation = .cloudRecognition }
        let record = try XCTUnwrap(JobRecord(item: item))
        let written = try await JobStore(directory: stateDirectory).replaceAll([record])
        XCTAssertTrue(written)
        return record
    }

    /// Runs `execute`, failing (instead of hanging the suite) if it does not end in time.
    private func executeWithin(
        _ options: CLIRunOptions, environment: CLIRunEnvironment, seconds: Double = 20
    ) async throws -> CLIRunOutcome {
        try await awaitWithin(Task { await CLIRunCommand.execute(options, environment: environment) }, seconds: seconds)
    }

    private func awaitWithin(_ run: Task<CLIRunOutcome, Never>, seconds: Double = 20) async throws -> CLIRunOutcome {
        let box = OutcomeBox()
        Task { box.value = await run.value }
        let deadline = Date().addingTimeInterval(seconds)
        while box.value == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        return try XCTUnwrap(box.value, "the run did not end within \(seconds) s")
    }

    /// A local video force-quit after its (paid) translation was written.
    private func writeRecordWithTranslationDone(
        screenText: Bool, glosses: Bool = false, settings baseSettings: AppSettings? = nil
    ) async throws -> (JobRecord, URL) {
        let folder = stateDirectory.appendingPathComponent("downloads/talk", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("talk.mp4")
        try Data("video bytes".utf8).write(to: video)
        let subtitle = folder.appendingPathComponent("talk.local-asr.en.srt")
        try ScreenTextPipelineTests.englishSubtitle.write(to: subtitle, atomically: true, encoding: .utf8)
        let translated = folder.appendingPathComponent("talk.local-asr.en.zh.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: translated, atomically: true, encoding: .utf8)
        // Glosses are anchored in the cue-by-cue document the translator writes.
        if glosses { try GlossFixtures.writeDocument(besideTranslatedSubtitle: translated) }

        let source = "moongate-library://\(UUID().uuidString)"
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        let request = DownloadRequest(
            url: source, videoID: "library-3", formatID: "best",
            subtitleLangs: [], autoSubtitleLangs: [],
            subtitleTracks: [track], primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: folder, preferredTitle: "talk", outputFormat: .original
        )
        let info = VideoInfo(sourceURL: source, videoID: "library-3", title: "talk", durationText: nil,
                             thumbnailURL: nil, uploader: nil,
                             formats: [FormatChoice(id: "best", label: "Best")], subtitles: [])
        var settings = baseSettings ?? llmTranslationSettings(token: "")
        settings.localASREnabled = true
        settings.translationTargetLanguage = "zh-Hans"
        settings.screenTextEnabled = screenText
        settings.glossesEnabled = glosses
        let plan = QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: false)
        var item = PipelineItem(
            id: UUID(), libraryItemID: UUID(), libraryVersionID: UUID(),
            title: "talk", thumbnailURL: nil, info: info, request: request,
            chineseMode: .srtOnly, settings: settings,
            stage: .translating, progress: nil, overallProgress: nil, speedText: nil,
            remainingSeconds: nil, progressPhase: nil,
            progressPlan: plan, workPlan: TaskWorkPlan(queuePlan: plan),
            statusText: nil, resultFiles: [video, subtitle, translated], isPaused: false,
            control: TaskControlToken(), skipDownloadWhenStarted: true, task: Task {}
        )
        item.downloadedVideo = video
        var record = try XCTUnwrap(JobRecord(item: item))
        record.stage = .translating
        record.paidStagesStarted = [.translation]
        record.translatedSubtitle = translated.path
        let written = try await JobStore(directory: stateDirectory).replaceAll([record])
        XCTAssertTrue(written)
        return (record, translated)
    }

    private static func screenTextStage(sender: ScreenTextFakeSender, hasCache: Bool) -> ScreenTextStage {
        ScreenTextStage(
            recognise: { _, _, _, _ in ScreenTextPipelineTests.recognition() },
            cachedRecognition: { _, _ in hasCache ? ScreenTextPipelineTests.recognition() : nil },
            sender: sender.send
        )
    }

    /// A download that was force-quit halfway: burned translated subtitles through an LLM.
    private func writeUnfinishedDownloadRecord() async throws -> JobRecord {
        let url = "https://www.youtube.com/watch?v=abc123"
        let track = SubtitleChoice(languageCode: "en", label: "English", sourceKind: .manual)
        let request = DownloadRequest(
            url: url, videoID: "abc123", formatID: "best",
            subtitleLangs: ["en"], autoSubtitleLangs: [],
            subtitleTracks: [track], primarySubtitleTrackID: track.id,
            destinationDirectory: stateDirectory.appendingPathComponent("downloads/A title", isDirectory: true),
            preferredTitle: "A title"
        )
        let info = VideoInfo(
            sourceURL: url, videoID: "abc123", title: "A title", durationText: "1:00",
            thumbnailURL: nil, uploader: nil,
            formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
        )
        let plan = QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: true)
        let item = PipelineItem(
            id: UUID(), libraryItemID: UUID(), libraryVersionID: UUID(),
            title: info.title, thumbnailURL: nil, info: info, request: request,
            chineseMode: .burnIn, settings: llmTranslationSettings(token: ""),
            stage: .downloading, progress: nil, overallProgress: nil, speedText: nil,
            remainingSeconds: nil, progressPhase: nil,
            progressPlan: plan, workPlan: TaskWorkPlan(queuePlan: plan),
            statusText: nil, resultFiles: [], isPaused: false,
            control: TaskControlToken(), skipDownloadWhenStarted: false, task: Task {}
        )
        let record = try XCTUnwrap(JobRecord(item: item))
        let written = try await JobStore(directory: stateDirectory).replaceAll([record])
        XCTAssertTrue(written)
        return record
    }

    // MARK: - Helpers

    private func environment(engine: any DownloadEngine = CountingEngine(), lines: LineCollector = LineCollector()) -> CLIRunEnvironment {
        CLIRunEnvironment(
            engine: engine,
            needsHEVCRelabel: { _ in false },
            credentialStore: InMemoryCredentialStore(),
            makeComponents: { _, _ in nil },
            makeTranslator: { _ in UnusedTranslator() },
            makeBurner: { UnusedBurner() },
            progress: { lines.append($0) },
            pollNanoseconds: 10_000_000
        )
    }

    private func llmTranslationSettings(token: String) -> AppSettings {
        var settings = AppSettings()
        settings.translationFollowsDefault = false
        settings.translationEngine = .anthropicCompatible
        settings.translationProvider = .anthropic
        settings.translationBaseURL = "https://llm.example.com"
        settings.translationModel = "model"
        settings.translationAuthToken = token
        settings.smartTranslationPromptsEnabled = false
        return settings
    }

    /// DeepSeek's own endpoint on the OpenAI-compatible engine: the one service that can make glosses.
    private func deepSeekSettings(token: String) -> AppSettings {
        var settings = AppSettings()
        settings.translationFollowsDefault = false
        settings.translationEngine = .openAICompatible
        settings.translationProvider = .openai
        settings.translationBaseURL = "https://api.deepseek.com"
        settings.translationModel = "deepseek-chat"
        settings.translationAuthToken = token
        settings.smartTranslationPromptsEnabled = false
        return settings
    }

    private func appleTranslationSettings() -> AppSettings {
        var settings = AppSettings()
        settings.translationFollowsDefault = false
        settings.translationEngine = .appleTranslationLowLatency
        settings.aiEngine = .appleTranslationLowLatency
        settings.summaryFollowsDefault = true
        settings.smartTranslationPromptsEnabled = false
        return settings
    }

    /// Writes the settings as a file the state directory could hold, token included, as an
    /// old settings file would have it.
    private func writeStateSettings(_ settings: AppSettings) throws {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any]
        )
        object["translationAuthToken"] = settings.translationAuthToken
        try JSONSerialization.data(withJSONObject: object).write(to: stateDirectory.appendingPathComponent("settings.json"))
    }

    private func writePlaceholderVideo(named name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data("not really a video".utf8).write(to: url)
        return url
    }

    private func generateVideo(with ffmpeg: String, to url: URL) async throws {
        let (status, tail) = try await YtDlpEngine.runStreaming(
            ProcessSpec(executable: URL(fileURLWithPath: ffmpeg), arguments: [
                "-nostdin", "-y", "-loglevel", "error",
                "-f", "lavfi", "-i", "testsrc=size=160x120:rate=10", "-t", "1",
                "-pix_fmt", "yuv420p", "-c:v", "libx264", url.path,
            ], environment: YtDlpEngine.subprocessEnvironment()),
            program: "ffmpeg",
            options: ProcessRunOptions(stopPolicy: .interruptThenKill(grace: 3, scope: .directChildren))
        ) { _ in }
        guard status == 0 else { throw XCTSkip("this ffmpeg could not generate a test video: \(tail)") }
    }
}

private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
}

/// Counts every call; a test that expects no reading or download asserts zero.
private final class CountingEngine: DownloadEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    private func note() { lock.lock(); count += 1; lock.unlock() }

    func resolveCandidates(for input: String) async throws -> [VideoCandidate] {
        note()
        throw MoongateError.sniffFailed("not used")
    }
    func analyze(url: String) async throws -> VideoInfo {
        note()
        throw MoongateError.analyzeFailed("not used")
    }
    func download(_ request: DownloadRequest, control: TaskControlToken?,
                  progress: @escaping @Sendable (DownloadProgress) -> Void) async throws -> DownloadResult {
        note()
        throw MoongateError.downloadFailed("not used")
    }
    func invalidateInfoCache(for url: String) {}
}

@MainActor
private final class OutcomeBox {
    var value: CLIRunOutcome?
}

@MainActor
private final class InterruptSlot {
    var action: (@MainActor () -> Void)?
}

/// Reads one video; its download runs until it is told to stop, like a long yt-dlp.
private final class BlockingEngine: DownloadEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var didStart = false
    private var didSeeCancel = false
    var started: Bool { lock.withLock { didStart } }
    var sawCancel: Bool { lock.withLock { didSeeCancel } }

    func resolveCandidates(for input: String) async throws -> [VideoCandidate] {
        [VideoCandidate(url: input, kind: .supported, title: input)]
    }
    func analyze(url: String) async throws -> VideoInfo {
        VideoInfo(
            sourceURL: url, videoID: "vid2", title: "Long video",
            durationText: "1:00:00", thumbnailURL: nil, uploader: nil,
            formats: [FormatChoice(id: "best", label: "best")], subtitles: []
        )
    }
    func download(_ request: DownloadRequest, control: TaskControlToken?,
                  progress: @escaping @Sendable (DownloadProgress) -> Void) async throws -> DownloadResult {
        lock.withLock { didStart = true }
        let deadline = Date().addingTimeInterval(30)
        while !(control?.isCancelled ?? false), !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let cancelled = control?.isCancelled == true || Task.isCancelled
        lock.withLock { didSeeCancel = cancelled }
        throw CancellationError()
    }
    func invalidateInfoCache(for url: String) {}
}

/// Reads one fixed video and "downloads" it by copying a local file.
private final class FileEngine: DownloadEngine, @unchecked Sendable {
    private let video: URL
    private let lock = NSLock()
    private var stored: [DownloadRequest] = []
    var requests: [DownloadRequest] { lock.lock(); defer { lock.unlock() }; return stored }

    private let formats: [FormatChoice]

    init(video: URL, formats: [FormatChoice] = [FormatChoice(id: "best", label: "best")]) {
        self.video = video
        self.formats = formats
    }

    func resolveCandidates(for input: String) async throws -> [VideoCandidate] {
        [VideoCandidate(url: input, kind: .supported, title: input)]
    }
    func analyze(url: String) async throws -> VideoInfo {
        VideoInfo(
            sourceURL: url, videoID: "vid1", title: "Example title",
            durationText: "0:01", thumbnailURL: nil, uploader: nil,
            formats: formats, subtitles: []
        )
    }
    func download(_ request: DownloadRequest, control: TaskControlToken?,
                  progress: @escaping @Sendable (DownloadProgress) -> Void) async throws -> DownloadResult {
        lock.lock(); stored.append(request); lock.unlock()
        try FileManager.default.createDirectory(at: request.destinationDirectory, withIntermediateDirectories: true)
        let file = request.destinationDirectory.appendingPathComponent("Example title [vid1].mp4")
        try FileManager.default.copyItem(at: video, to: file)
        return DownloadResult(files: [file])
    }
    func invalidateInfoCache(for url: String) {}
}

private struct UnusedTranslator: SubtitleTranslator {
    func translate(
        srtFile: URL, style: SubtitleStyle, control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        throw MoongateError.translateFailed("not used")
    }
}

private struct UnusedBurner: SubtitleBurner {
    func burn(
        video: URL, subtitle: URL, maxHeight: Int?, backend: EncodeBackend, alwaysH264: Bool,
        control: TaskControlToken?, outputTag: String?, subtitleFontScale: Double,
        subtitleAlignment: Int, subtitleColorBGRHex: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        throw MoongateError.burnFailed("not used")
    }
}
