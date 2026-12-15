import Foundation
@testable import MoongateMobileCore
import XCTest
@testable import Moongate
@testable import MoongateCore

/// A video that already has an uploaded subtitle in the translation target language: it can
/// be used instead of an AI translation. Every model and engine here is a fake; nothing is
/// downloaded, translated or encoded.
@MainActor
final class PlatformTargetSubtitleTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("platform-subs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Which track counts

    private func track(_ code: String, _ kind: SubtitleSourceKind, provider: String = "youtube") -> SubtitleChoice {
        SubtitleChoice(languageCode: code, label: code, sourceKind: kind, provider: provider)
    }

    func testAnUploadedTrackInExactlyTheTargetLanguageIsPicked() {
        let choices = [track("en", .manual), track("zh-Hans", .manual), track("zh-Hant", .manual)]
        let picked = PlatformTargetSubtitle.targetLanguageTrack(
            choices: choices, sourceLanguageCode: "en", targetLanguageCode: "zh-Hans"
        )
        XCTAssertEqual(picked?.languageCode, "zh-Hans")

        let traditional = PlatformTargetSubtitle.targetLanguageTrack(
            choices: choices, sourceLanguageCode: "en", targetLanguageCode: "zh-Hant"
        )
        XCTAssertEqual(traditional?.languageCode, "zh-Hant", "Simplified is not Traditional")
    }

    func testMachineTracksAndOtherScriptsAreIgnored() {
        let automatic = [track("en", .manual), track("zh-Hans", .platformAuto)]
        XCTAssertNil(PlatformTargetSubtitle.targetLanguageTrack(
            choices: automatic, sourceLanguageCode: "en", targetLanguageCode: "zh-Hans"
        ), "YouTube's automatic (and auto-translated) captions never count")

        let bilibiliAI = [track("ai-zh", .manual, provider: "bilibili"), track("ai-en", .manual, provider: "bilibili")]
        XCTAssertNil(PlatformTargetSubtitle.targetLanguageTrack(
            choices: bilibiliAI, sourceLanguageCode: "ja", targetLanguageCode: "zh-Hans"
        ), "Bilibili's AI subtitles are machine output even though normalising strips the prefix")
        XCTAssertNil(PlatformTargetSubtitle.targetLanguageTrack(
            choices: [track("ai-en", .manual, provider: "bilibili")], sourceLanguageCode: "zh-Hans", targetLanguageCode: "en"
        ))

        XCTAssertNil(PlatformTargetSubtitle.targetLanguageTrack(
            choices: [track("en", .manual), track("zh-Hant", .manual)], sourceLanguageCode: "en", targetLanguageCode: "zh-Hans"
        ), "A Traditional track is not a Simplified translation")
    }

    func testNothingIsPickedWhenTheSourceIsAlreadyTheTarget() {
        let choices = [track("zh-Hans", .manual), track("en", .manual)]
        XCTAssertNil(PlatformTargetSubtitle.targetLanguageTrack(
            choices: choices, sourceLanguageCode: "zh-Hans", targetLanguageCode: "zh-Hans"
        ))
        // The request keeps exactly one track: the source, as today.
        let planned = PlatformTargetSubtitle.requestedTracks(
            source: choices[0], choices: choices, targetLanguageCode: "zh-Hans", mode: .burnIn, preference: .ask
        )
        XCTAssertEqual(planned.tracks, [choices[0]])
        XCTAssertEqual(planned.subtitleLangs, ["zh-Hans"])
    }

    func testABareChineseCodeNeedsItsTextChecked() {
        let bare = [track("en", .manual), track("zh", .manual)]
        XCTAssertEqual(PlatformTargetSubtitle.targetLanguageTrack(
            choices: bare, sourceLanguageCode: "en", targetLanguageCode: "zh-Hans"
        )?.languageCode, "zh")
        XCTAssertTrue(PlatformTargetSubtitle.needsScriptCheck(rawLanguageCode: "zh"))
        XCTAssertFalse(PlatformTargetSubtitle.needsScriptCheck(rawLanguageCode: "zh-Hans"))

        XCTAssertEqual(ChineseScript.of("但我不知道我在这里做什么，也不知道我在看什么，也不知道接下来该做什么。"), .simplified)
        XCTAssertEqual(ChineseScript.of("但我不知道我在這裡做什麼，也不知道我在看什麼，也不知道接下來該做什麼。"), .traditional)
        XCTAssertEqual(ChineseScript.of("好的"), .unknown, "Too short to tell")
    }

    // MARK: What a new task asks for

    func testANewTaskRequestsBothFilesAndMarksTheTarget() {
        let source = track("en", .manual)
        let target = track("zh-Hans", .manual)
        let choices = [source, target, track("zh-Hans", .platformAuto)]
        var settings = AppSettings()
        settings.translationTargetLanguage = "zh-Hans"

        let asking = ViewModel.plannedSubtitleTracks(source: source, choices: choices, mode: .burnIn, settings: settings)
        XCTAssertEqual(asking.subtitleLangs, ["en", "zh-Hans"])
        XCTAssertEqual(asking.autoSubtitleLangs, [])
        XCTAssertEqual(asking.tracks.first, source, "The source track is exactly the one the decision picked")
        let marked = try? XCTUnwrap(asking.tracks.last)
        XCTAssertEqual(marked?.id, target.id)
        XCTAssertEqual(marked?.metadata[PlatformTargetSubtitle.roleKey], PlatformTargetSubtitle.roleValue)
        XCTAssertEqual(marked?.metadata[PlatformTargetSubtitle.useKey], "ask")

        settings.platformTargetSubtitleChoice = .usePlatform
        let using = ViewModel.plannedSubtitleTracks(source: source, choices: choices, mode: .srtOnly, settings: settings)
        XCTAssertEqual(using.tracks.last?.metadata[PlatformTargetSubtitle.useKey], "platform")

        settings.platformTargetSubtitleChoice = .aiTranslate
        let ai = ViewModel.plannedSubtitleTracks(source: source, choices: choices, mode: .burnIn, settings: settings)
        XCTAssertEqual(ai.tracks, [source], "Translating with AI downloads only the source, as before")
        XCTAssertEqual(ai.subtitleLangs, ["en"])

        settings.platformTargetSubtitleChoice = .ask
        let noTranslation = ViewModel.plannedSubtitleTracks(source: source, choices: choices, mode: .burnOriginal, settings: settings)
        XCTAssertEqual(noTranslation.tracks, [source])

        // An automatic source keeps its own list; the target joins the uploaded ones.
        let autoSource = track("ja", .platformAuto)
        let mixed = ViewModel.plannedSubtitleTracks(source: autoSource, choices: [autoSource, target], mode: .burnIn, settings: settings)
        XCTAssertEqual(mixed.autoSubtitleLangs, ["ja"])
        XCTAssertEqual(mixed.subtitleLangs, ["zh-Hans"])
    }

    func testTheChoiceTravelsWithTheRequestAndItsJobRecord() throws {
        let request = makeRequest(use: .ask)
        XCTAssertEqual(request.platformTargetUse, .ask)
        XCTAssertEqual(request.primarySubtitleTrack?.languageCode, "en", "The primary source is unchanged")
        let chosen = request.withPlatformTargetUse(.platform)
        XCTAssertEqual(chosen.platformTargetUse, .platform)
        XCTAssertEqual(chosen.primarySubtitleTrackID, request.primarySubtitleTrackID)
        XCTAssertEqual(chosen.subtitleLangs, request.subtitleLangs)

        let item = pipelineItem(request: chosen)
        let record = try XCTUnwrap(JobRecord(item: item))
        let decoded = try JSONDecoder().decode(JobRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded.request.downloadRequest.platformTargetUse, .platform)
        XCTAssertEqual(decoded.request.downloadRequest.platformTargetTrack?.languageCode, "zh-Hans")
    }

    // MARK: The setting

    func testTheSettingIsWrittenOnlyWhenNotTheDefault() throws {
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as? [String: Any]
        XCTAssertNil(defaults?["platformTargetSubtitleChoice"], "Absent means ask")

        var settings = AppSettings()
        settings.platformTargetSubtitleChoice = .usePlatform
        let data = try JSONEncoder().encode(settings)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(object?["platformTargetSubtitleChoice"] as? String, "usePlatform")
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: data).platformTargetSubtitleChoice, .usePlatform)

        let unknown = Data(#"{"platformTargetSubtitleChoice":"somethingNewer"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: unknown).platformTargetSubtitleChoice, .ask)
        XCTAssertTrue(JobRecord.keptSettingsKeys.contains("platformTargetSubtitleChoice"))
    }

    func testEveryNewStringIsInAllThreeLanguages() {
        let keys = [
            L.PlatformSubtitles.settingTitle, L.PlatformSubtitles.settingAsk, L.PlatformSubtitles.settingUsePlatform,
            L.PlatformSubtitles.settingAITranslate, L.PlatformSubtitles.settingFooter, L.PlatformSubtitles.question,
            L.PlatformSubtitles.useOwn, L.PlatformSubtitles.useAI, L.PlatformSubtitles.waitingForChoice,
            L.PlatformSubtitles.noteMissingUsedAI, L.PlatformSubtitles.noteMissingNoFallback,
            L.PlatformSubtitles.noteWrongScriptUsedAI, L.PlatformSubtitles.noteWrongScriptNoFallback,
            L.PlatformSubtitles.notePairingFailed, L.PlatformSubtitles.sourceLabel,
            L.PlatformSubtitles.retranslateWithAI, L.PlatformSubtitles.languageZhHans,
            L.PlatformSubtitles.languageZhHant, L.PlatformSubtitles.languageEnglish,
        ]
        for key in keys {
            XCTAssertNotNil(LocalizationTables.en[key], key)
            XCTAssertNotNil(LocalizationTables.zhHans[key], key)
            XCTAssertNotNil(LocalizationTables.zhHant[key], key)
        }
        XCTAssertEqual(LocalizationTables.zhHans[L.PlatformSubtitles.question].map { String(format: $0, "简体中文") }, "视频自带简体中文字幕")
    }

    // MARK: Pairing

    func testPairingTheRealFilesThirtyMillisecondsApart() throws {
        let result = PlatformTranslationPairing.pair(
            source: parseSubtitleCues(Fixture.english, fileName: "v.en.srt"),
            target: parseSubtitleCues(Fixture.chinese, fileName: "v.zh-Hans.srt")
        )
        XCTAssertTrue(result.passesGate, "target \(result.targetCoverage), source \(result.sourceCoverage)")
        XCTAssertEqual(result.sourceCoverage, 1)
        XCTAssertEqual(result.targetCoverage, 1, "The music the Chinese track describes on its own needs no English line")
        // The target keeps its own times and text.
        XCTAssertEqual(result.cues.map(\.start).prefix(2), ["00:00:00,000", "00:00:02,117"])
        XCTAssertEqual(result.translatedLines.prefix(3), ["（轻柔的音乐）", "（撕开信封的声音）", "（信件碰撞的声音）"])
        XCTAssertEqual(result.cues.map(\.text), [
            "",
            "(envelope rips)",
            "(letters clattering)",
            "- Okay.",
            "Hey.",
            "- Hey. - I got your package,",
            "and I'm not sure what I'm doing here or looking at,",
            "or what I'm supposed to do next.",
        ])
    }

    func testSeveralSourceLinesJoinOneTargetLine() {
        let source = [
            SubtitleCue(index: 1, start: "00:00:11,219", end: "00:00:11,800", text: "Hey."),
            SubtitleCue(index: 2, start: "00:00:11,800", end: "00:00:12,400", text: "I got\nyour package,"),
            SubtitleCue(index: 3, start: "00:00:12,420", end: "00:00:14,460", text: "and here I am."),
        ]
        let target = [
            SubtitleCue(index: 1, start: "00:00:11,250", end: "00:00:12,420", text: "嘿，我收到你的包裹了，"),
            SubtitleCue(index: 2, start: "00:00:12,420", end: "00:00:14,460", text: "我来了。"),
        ]
        let result = PlatformTranslationPairing.pair(source: source, target: target)
        XCTAssertEqual(result.cues.map(\.text), ["Hey. I got your package,", "and here I am."])
        XCTAssertEqual(result.translatedLines, ["嘿，我收到你的包裹了，", "我来了。"])
        XCTAssertTrue(result.passesGate)
    }

    func testTracksThatDoNotLineUpFailTheGate() {
        let source = parseSubtitleCues(Fixture.english, fileName: "v.en.srt")
        // The same Chinese lines, a minute later: a different cut of the video.
        let shifted = parseSubtitleCues(Fixture.chinese, fileName: "v.zh-Hans.srt").map { cue in
            SubtitleCue(
                index: cue.index,
                start: secondsToSRTTime((srtTimeToSeconds(cue.start) ?? 0) + 60),
                end: secondsToSRTTime((srtTimeToSeconds(cue.end) ?? 0) + 60),
                text: cue.text
            )
        }
        let result = PlatformTranslationPairing.pair(source: source, target: shifted)
        XCTAssertFalse(result.passesGate)
        XCTAssertEqual(result.sourceCoverage, 0)
    }

    // MARK: Inside a task

    func testUsingThePlatformSubtitleNeverCallsTheTranslator() async throws {
        let translator = CountingTranslator()
        let burner = RecordingBurner()
        let pick = GlossFakeTextSender { _ in "1|信件|物品" }
        let runner = makeRunner(translator: translator, burner: burner, pick: pick)
        var settings = GlossFixtures.settings()
        settings.glossesEnabled = true
        XCTAssertTrue(PipelineRunner.translationCostsMoney(settings), "A paid service is set up, and still unused")
        let id = try enqueue(in: runner, use: .platform, mode: .burnIn, settings: settings)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertFalse(item.partialFailure)
        XCTAssertEqual(translator.calls, 0)
        XCTAssertTrue(item.paidStagesStarted.isEmpty)
        XCTAssertNil(item.translatedSubtitle, "Nothing was paid for, so nothing is kept as a paid translation")
        XCTAssertTrue(item.usedPlatformTranslation)
        XCTAssertEqual(item.executedModels.translation, PlatformTargetSubtitle.executedLabel)
        XCTAssertFalse(item.screenTextNote?.contains("AI") == true, "No fallback: \(item.screenTextNote ?? "")")

        let translated = directory.appendingPathComponent("video.en.zh-Hans.srt")
        XCTAssertTrue(item.resultFiles.contains(translated), "Named like an AI translation")
        XCTAssertTrue(TranslationLanguage.isTranslatedSubtitleFileName(translated.lastPathComponent))
        let srt = try String(contentsOf: translated, encoding: .utf8)
        XCTAssertTrue(srt.contains("00:00:02,117 --> 00:00:03,440\n（撕开信封的声音）\n(envelope rips)"), srt)
        XCTAssertNotNil(PipelineRunner.subtitleDocumentSidecar(forTranslatedSubtitle: translated))
        XCTAssertEqual(burner.subtitles.map(\.lastPathComponent), ["video.en.zh-Hans.srt"], "The burn uses that file")
        XCTAssertEqual(pick.calls.count, 1, "Glosses still run on it")

        // A record written while it was on its translation step marks nothing as paid.
        var translating = item
        translating.stage = .translating
        let record = try XCTUnwrap(JobRecord(item: translating))
        XCTAssertTrue(record.paidStagesStarted.isEmpty)
    }

    func testTranslatedOnlyStyleWritesTheTargetAsItIs() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(translator: translator)
        var settings = GlossFixtures.settings()
        settings.subtitleStyle = .chineseOnly
        let id = try enqueue(in: runner, use: .platform, mode: .srtOnly, settings: settings)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertEqual(translator.calls, 0)
        let srt = try String(contentsOf: directory.appendingPathComponent("video.en.zh-Hans.srt"), encoding: .utf8)
        XCTAssertTrue(srt.contains("00:00:02,117 --> 00:00:03,440\n（撕开信封的声音）\n\n"), srt)
        XCTAssertFalse(srt.contains("envelope"))
    }

    func testBilingualFallsBackToTheTargetAloneWhenTheTracksDoNotLineUp() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(translator: translator)
        let shifted = Fixture.chinese.replacingOccurrences(of: "00:00:", with: "00:01:")
        let id = try enqueue(in: runner, use: .platform, mode: .srtOnly, settings: GlossFixtures.settings(), chinese: shifted)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertEqual(translator.calls, 0)
        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.PlatformSubtitles.notePairingFailed, PlatformTargetSubtitle.languageName(for: "zh-Hans")))
        let srt = try String(contentsOf: directory.appendingPathComponent("video.en.zh-Hans.srt"), encoding: .utf8)
        XCTAssertFalse(srt.contains("envelope"), "No line of the original is shown when they do not pair")
    }

    func testChoosingAITranslatesAsBefore() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(translator: translator)
        let id = try enqueue(in: runner, use: .ai, mode: .srtOnly, settings: GlossFixtures.settings())

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertEqual(translator.calls, 1)
        XCTAssertEqual(translator.sources.map(\.lastPathComponent), ["video.en.srt"], "The source stays the source")
        XCTAssertFalse(item.usedPlatformTranslation)
        XCTAssertEqual(item.paidStagesStarted, [.translation])
    }

    func testAMissingPlatformFileFallsBackToAIAndSaysSo() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(translator: translator)
        let id = try enqueue(in: runner, use: .platform, mode: .srtOnly, settings: GlossFixtures.settings(), chinese: nil)

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(item.stage, .done)
        XCTAssertEqual(translator.calls, 1)
        XCTAssertFalse(item.usedPlatformTranslation)
        XCTAssertEqual(item.screenTextNote, CoreL10n.t(L.PlatformSubtitles.noteMissingUsedAI, PlatformTargetSubtitle.languageName(for: "zh-Hans")))
    }

    func testAMissingPlatformFileWithoutLeaveToPayStopsTranslating() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(translator: translator)
        let id = try enqueue(
            in: runner, use: .platform, mode: .srtOnly, settings: GlossFixtures.settings(), chinese: nil, aiFallback: false
        )

        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done || $0.stage.isFailed }

        XCTAssertEqual(translator.calls, 0)
        XCTAssertTrue(item.partialFailure)
        XCTAssertTrue(item.paidStagesStarted.isEmpty)
    }

    func testAskingWaitsAtTranslationAndTheChoiceCarriesOn() async throws {
        let translator = CountingTranslator()
        let burner = RecordingBurner()
        let runner = makeRunner(translator: translator, burner: burner)
        let id = try enqueue(in: runner, use: .ask, mode: .burnIn, settings: GlossFixtures.settings())

        XCTAssertTrue(runner.start(id: id))
        let waiting = try await waitFor(id, in: runner) { $0.stage.isFailed || $0.stage == .done }

        XCTAssertTrue(waiting.awaitingSubtitleSourceChoice)
        XCTAssertEqual(waiting.stage, .failed(CoreL10n.t(L.PlatformSubtitles.waitingForChoice)))
        XCTAssertNil(waiting.awaitingPaidConfirmation, "Not a paid stage")
        XCTAssertEqual(translator.calls, 0)
        XCTAssertTrue(burner.subtitles.isEmpty)
        let record = try XCTUnwrap(JobRecord(item: waiting))
        XCTAssertEqual(record.stage, .awaitingConfirmation, "It is kept, so a force quit asks again (see testAWaitingTaskAsksAgainAfterAForceQuit)")
        XCTAssertNil(record.awaitingConfirmation)

        XCTAssertTrue(runner.choosePlatformTargetSubtitle(id, use: .platform))
        let done = try await waitFor(id, in: runner) { $0.stage == .done || ($0.stage.isFailed && !$0.awaitingSubtitleSourceChoice) }
        XCTAssertEqual(done.stage, .done)
        XCTAssertEqual(translator.calls, 0)
        XCTAssertEqual(done.request.platformTargetUse, .platform)
        XCTAssertEqual(burner.subtitles.map(\.lastPathComponent), ["video.en.zh-Hans.srt"])
    }

    func testAskingAndChoosingAITranslates() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(translator: translator)
        let id = try enqueue(in: runner, use: .ask, mode: .srtOnly, settings: GlossFixtures.settings())

        XCTAssertTrue(runner.start(id: id))
        _ = try await waitFor(id, in: runner) { $0.awaitingSubtitleSourceChoice }
        XCTAssertTrue(runner.choosePlatformTargetSubtitle(id, use: .ai))
        let done = try await waitFor(id, in: runner) { $0.stage == .done || ($0.stage.isFailed && !$0.awaitingSubtitleSourceChoice) }

        XCTAssertEqual(done.stage, .done)
        XCTAssertEqual(translator.calls, 1)
        XCTAssertFalse(runner.choosePlatformTargetSubtitle(id, use: .platform), "A finished task has nothing to choose")
    }

    func testAResumedTaskReusesThePlatformTranslation() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(translator: translator)
        let video = directory.appendingPathComponent("video.mp4")
        try Data("video".utf8).write(to: video)
        let english = directory.appendingPathComponent("video.en.srt")
        try Fixture.english.write(to: english, atomically: true, encoding: .utf8)
        let chinese = directory.appendingPathComponent("video.zh-Hans.srt")
        try Fixture.chinese.write(to: chinese, atomically: true, encoding: .utf8)

        var item = pipelineItem(request: makeRequest(use: .platform), settings: GlossFixtures.settings())
        item.resultFiles = [video, english, chinese]
        item.downloadedVideo = video
        let record = try XCTUnwrap(JobRecord(item: item))
        XCTAssertTrue(record.paidStagesStarted.isEmpty)

        XCTAssertTrue(runner.resume(record: record))
        let first = try await waitFor(record.id, in: runner) { $0.stage == .done || $0.stage.isFailed }
        XCTAssertEqual(first.stage, .done)
        XCTAssertEqual(translator.calls, 0)
        XCTAssertNil(first.awaitingPaidConfirmation, "Nothing paid, nothing to confirm")
        let translated = directory.appendingPathComponent("video.en.zh-Hans.srt")
        let written = try FileManager.default.attributesOfItem(atPath: translated.path)[.modificationDate] as? Date

        // Killed again after the file was written: the second run finds it as it was.
        let again = PipelineRunner(
            engine: NoDownloadEngine(), makeTranslator: { _ in translator }, makeBurner: { RecordingBurner() },
            needsHEVCRelabel: { _ in false }
        )
        again.availableCapacity = { _ in nil }
        var second = record
        second.artifacts.append(JobRecord.Artifact(role: .subtitle, path: translated.path, size: nil))
        XCTAssertTrue(again.resume(record: second))
        let resumed = try await waitFor(record.id, in: again) { $0.stage == .done || $0.stage.isFailed }
        XCTAssertEqual(resumed.stage, .done)
        XCTAssertEqual(translator.calls, 0)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: translated.path)[.modificationDate] as? Date, written)
    }

    // MARK: The command line

    func testTheCommandLineCanUseThePlatformSubtitleWithoutPaying() throws {
        let link = "https://www.youtube.com/watch?v=abc"
        let options = try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "burn", "--platform-subtitles", "use"])
        XCTAssertEqual(options.platformSubtitles, .use)
        XCTAssertEqual(try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "burn"]).platformSubtitles, .ai)

        var settings = GlossFixtures.settings()
        settings.translationTargetLanguage = "zh-Hans"
        let plan = CLIRunPlanner.plan(options: options, settings: settings, localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(plan.paidStages, [])
        XCTAssertNil(plan.blocker, "Without --allow-paid it may still run")
        XCTAssertTrue(plan.steps.contains { $0.hasPrefix("use the video's own zh-Hans subtitles") })

        var ai = options
        ai.platformSubtitles = .ai
        let paid = CLIRunPlanner.plan(options: ai, settings: settings, localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(paid.paidStages, ["translation"])
        XCTAssertEqual(paid.blocker, .paidStageNotAllowed)

        for mistake in [
            [link, "--state-dir", "/s", "--platform-subtitles", "use"],
            [link, "--state-dir", "/s", "--choice", "burn", "--no-translate", "--platform-subtitles", "use"],
            [link, "--state-dir", "/s", "--choice", "burn", "--platform-subtitles", "maybe"],
            ["--resume", UUID().uuidString, "--state-dir", "/s", "--platform-subtitles", "use"],
        ] {
            XCTAssertThrowsError(try CLIRunOptions.parse(mistake), "\(mistake)")
        }
    }

    // MARK: The library

    func testAVersionThatUsedThePlatformSubtitleCanBeTranslatedAgain() throws {
        let previous = LibraryProcessingConfiguration(
            subtitleMode: ChineseSubtitleMode.burnIn.rawValue,
            subtitleSource: SubtitleSourceKind.manual.rawValue,
            targetLanguage: "zh-Hans",
            translationSource: PlatformTargetSubtitle.librarySourceValue
        )
        let old = try JSONDecoder().decode(
            LibraryProcessingConfiguration.self,
            from: Data(#"{"subtitleMode":"burnIn","translationModel":"deepseek-chat"}"#.utf8)
        )
        XCTAssertNil(old.translationSource, "Older files read as before")
        let encodedOld = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any]
        XCTAssertNil(encodedOld?["translationSource"], "And are written as before")

        var draft = previous
        draft.translationSource = nil
        let plan = ReprocessPlanner.plan(for: ReprocessRequest(
            sourceVersionID: UUID(),
            changedFields: [.subtitleSource],
            configuration: draft,
            previousConfiguration: previous
        ))
        XCTAssertTrue(plan.steps.contains(.translate))
        XCTAssertFalse(plan.steps.contains(.transcribe))

        XCTAssertTrue(ViewModel.subtitleFile(URL(fileURLWithPath: "/v/video.zh-Hans.srt"), isIn: "zh-Hans"))
        XCTAssertFalse(ViewModel.subtitleFile(URL(fileURLWithPath: "/v/video.en.srt"), isIn: "zh-Hans"))
    }

    // MARK: Waiting across a force quit

    func testAWaitingTaskAsksAgainAfterAForceQuit() async throws {
        let first = makeRunner(translator: CountingTranslator())
        let id = try enqueue(in: first, use: .ask, mode: .burnIn, settings: GlossFixtures.settings())
        XCTAssertTrue(first.start(id: id))
        let waiting = try await waitFor(id, in: first) { $0.awaitingSubtitleSourceChoice }
        let record = try XCTUnwrap(JobRecord(item: waiting))
        XCTAssertTrue(record.isAwaitingSubtitleSourceChoice)

        // What the library saved for it while it waited.
        let processing = LibraryWorkspaceModel.recordedProcessing(for: waiting, at: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(processing.state, .needsAttention)
        let library = LibraryItem(
            id: record.libraryItemID,
            title: "video",
            versions: [LibraryVersion(id: record.libraryVersionID, number: 1, processing: processing)]
        )
        let envelope = LibraryEnvelope(items: [library])
        XCTAssertEqual(JobResumeSelection.resumable([record], in: envelope).map(\.id), [record.id])

        // A record whose subtitle was already chosen is not taken for a waiting one.
        var other = record
        other.request = JobRecord(item: pipelineItem(request: makeRequest(use: .platform)))!.request
        XCTAssertFalse(other.isAwaitingSubtitleSourceChoice)
        XCTAssertTrue(JobResumeSelection.resumable([other], in: envelope).isEmpty)

        // The next launch: nothing runs, the question is back, and the answer carries on.
        let translator = CountingTranslator()
        let burner = RecordingBurner()
        let notices = NoticeRecorder()
        let next = makeRunner(translator: translator, burner: burner, notifier: notices)
        XCTAssertTrue(next.resume(record: record))
        let asked = try XCTUnwrap(next.items.first { $0.id == record.id })
        XCTAssertTrue(asked.awaitingSubtitleSourceChoice)
        XCTAssertEqual(asked.stage, .failed(CoreL10n.t(L.PlatformSubtitles.waitingForChoice)))
        XCTAssertNil(asked.awaitingPaidConfirmation)
        XCTAssertTrue(notices.received.isEmpty, "It was announced before the quit")
        XCTAssertEqual(translator.calls, 0)

        XCTAssertTrue(next.choosePlatformTargetSubtitle(record.id, use: .platform))
        let done = try await waitFor(record.id, in: next) {
            $0.stage == .done || ($0.stage.isFailed && !$0.awaitingSubtitleSourceChoice)
        }
        XCTAssertEqual(done.stage, .done)
        XCTAssertEqual(translator.calls, 0)
        XCTAssertEqual(burner.subtitles.map(\.lastPathComponent), ["video.en.zh-Hans.srt"])
    }

    func testAWaitingTaskIsAnnounced() async throws {
        let notices = NoticeRecorder()
        let runner = makeRunner(translator: CountingTranslator(), notifier: notices)
        let id = try enqueue(in: runner, use: .ask, mode: .srtOnly, settings: GlossFixtures.settings())
        XCTAssertTrue(runner.start(id: id))
        _ = try await waitFor(id, in: runner) { $0.awaitingSubtitleSourceChoice }

        let notice = try XCTUnwrap(notices.received.last)
        XCTAssertEqual(notice.completedCount, 0)
        XCTAssertEqual(notice.waitingForChoiceCount, 1)
        XCTAssertEqual(notice.failedCount, 0, "Waiting is not failing")
        XCTAssertEqual(notice.titles, ["video"])

        let notifier = SystemQueueCompletionNotifier(settingsProvider: { AppSettings() }, canPost: { false })
        XCTAssertEqual(notifier.title(for: notice), CoreL10n.t(L.PlatformSubtitles.waitingForChoice))
        XCTAssertEqual(notifier.body(for: notice), "video")
        let batch = QueueCompletionNotification(
            completedCount: 2, partialFailureCount: 0, failedCount: 0, cancelledCount: 0,
            titles: ["a", "b"], libraryItemIDs: [UUID(), UUID()], waitingForChoiceCount: 1
        )
        XCTAssertTrue(notifier.body(for: batch).hasSuffix(CoreL10n.t(L.PlatformSubtitles.waitingAlso, 1)))
        let several = QueueCompletionNotification(
            completedCount: 0, partialFailureCount: 0, failedCount: 0, cancelledCount: 0,
            titles: ["a", "b"], libraryItemIDs: [UUID(), UUID()], waitingForChoiceCount: 2
        )
        XCTAssertEqual(notifier.body(for: several), CoreL10n.t(L.PlatformSubtitles.waitingCount, 2))
    }

    // MARK: Picking the source when both files are there

    private func files(_ names: [String]) throws -> [URL] {
        try names.map { name in
            let url = directory.appendingPathComponent(name)
            try Fixture.english.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
    }

    func testTheSourceIsNeverTheVideosOwnTargetFile() throws {
        // zh-TW source (normalised to zh-Hant) with an uploaded Simplified track.
        let taiwan = try files(["v.zh-Hans.srt", "v.zh-TW.srt"])
        XCTAssertEqual(PipelineRunner.pickSourceSubtitle(
            from: taiwan, preferredLang: "zh-Hant",
            preferredTrack: track("zh-TW", .manual),
            excludingTargetTrack: PlatformTargetSubtitle.marked(track("zh-Hans", .manual), use: .platform)
        )?.lastPathComponent, "v.zh-TW.srt")

        // zh-CN source, English target: "en" sorts first.
        let mainland = try files(["v.en.srt", "v.zh-CN.srt"])
        XCTAssertEqual(PipelineRunner.pickSourceSubtitle(
            from: mainland, preferredLang: "zh-Hans",
            preferredTrack: track("zh-CN", .manual),
            excludingTargetTrack: PlatformTargetSubtitle.marked(track("en", .manual), use: .ask)
        )?.lastPathComponent, "v.zh-CN.srt")

        // An old code (iw, read as he) beside an English target.
        let hebrew = try files(["v.en.srt", "v.iw.srt"])
        XCTAssertEqual(PipelineRunner.pickSourceSubtitle(
            from: hebrew, preferredLang: "he",
            preferredTrack: track("iw", .manual),
            excludingTargetTrack: PlatformTargetSubtitle.marked(track("en", .manual), use: .platform)
        )?.lastPathComponent, "v.iw.srt")

        // Even the last fallback leaves the target alone.
        let onlyTarget = try files(["w.en.srt"])
        XCTAssertNil(PipelineRunner.pickSourceSubtitle(
            from: onlyTarget, preferredLang: "xx",
            preferredTrack: track("xx", .manual),
            excludingTargetTrack: PlatformTargetSubtitle.marked(track("en", .manual), use: .platform)
        ))
        // Without a target track nothing changes.
        XCTAssertEqual(PipelineRunner.pickSourceSubtitle(
            from: onlyTarget, preferredLang: "xx", preferredTrack: track("xx", .manual)
        )?.lastPathComponent, "w.en.srt")
    }

    func testAZhTWSourceWithASimplifiedTrackUsesThatTrack() async throws {
        let translator = CountingTranslator()
        let runner = makeRunner(translator: translator)
        let video = directory.appendingPathComponent("video.mp4")
        try Data().write(to: video)
        let source = directory.appendingPathComponent("video.zh-TW.srt")
        try Fixture.english.write(to: source, atomically: true, encoding: .utf8)
        let target = directory.appendingPathComponent("video.zh-Hans.srt")
        try Fixture.chinese.write(to: target, atomically: true, encoding: .utf8)
        let sourceTrack = SubtitleChoice(languageCode: "zh-TW", label: "zh-TW", sourceKind: .manual, provider: "youtube")
        let targetTrack = PlatformTargetSubtitle.marked(
            SubtitleChoice(languageCode: "zh-Hans", label: "zh-Hans", sourceKind: .manual, provider: "youtube"), use: .platform
        )
        let request = DownloadRequest(
            url: "https://www.youtube.com/watch?v=tw", videoID: "tw", formatID: "best",
            subtitleLangs: ["zh-TW", "zh-Hans"], autoSubtitleLangs: [],
            subtitleTracks: [sourceTrack, targetTrack], primarySubtitleTrackID: sourceTrack.id,
            preferredSubtitleLanguageCode: "zh-Hant", subtitleSourcePolicy: .autoBest,
            destinationDirectory: directory, preferredTitle: "video"
        )
        let id = runner.enqueueReprocess(
            info: VideoInfo(
                sourceURL: request.url, videoID: request.videoID, title: "video", durationText: nil,
                thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
            ),
            request: request, chineseMode: .srtOnly, settings: GlossFixtures.settings(),
            existingFiles: [video, target, source], libraryItemID: UUID(), libraryVersionID: UUID(),
            reuseExistingArtifacts: true, startImmediately: false
        )
        XCTAssertTrue(runner.start(id: id))
        let item = try await waitFor(id, in: runner) { $0.stage == .done || $0.stage.isFailed }
        XCTAssertEqual(item.stage, .done)
        XCTAssertEqual(translator.calls, 0, "The Simplified file is the translation, not the source")
        XCTAssertTrue(item.usedPlatformTranslation)
        XCTAssertTrue(item.resultFiles.contains(directory.appendingPathComponent("video.zh-TW.zh-Hans.srt")))
    }

    // MARK: Editing a queued task

    func testEditingAQueuedTaskKeepsOrReplansTheTargetTrack() throws {
        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        let english = track("en", .manual)
        let simplified = track("zh-Hans", .manual)
        let traditional = track("zh-Hant", .manual)
        let info = VideoInfo(
            sourceURL: "https://www.youtube.com/watch?v=abc", videoID: "abc", title: "video", durationText: nil,
            thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: "best", label: "Best")],
            subtitles: [english, simplified, traditional]
        )
        var settings = GlossFixtures.settings()
        settings.translationTargetLanguage = "zh-Hans"
        let source = english
        let request = DownloadRequest(
            url: info.sourceURL, videoID: info.videoID, formatID: "best",
            subtitleLangs: ["en", "zh-Hans"], autoSubtitleLangs: [],
            subtitleTracks: [source, PlatformTargetSubtitle.marked(simplified, use: .platform)],
            primarySubtitleTrackID: source.id, preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .autoBest, destinationDirectory: directory, preferredTitle: "video"
        )
        let id = model.queue.enqueue(info: info, request: request, chineseMode: .burnIn, settings: settings, startImmediately: false)
        func current() throws -> DownloadRequest { try XCTUnwrap(model.queue.items.first { $0.id == id }).request }

        // Another style: the answer stays.
        XCTAssertTrue(model.updateQueuedTaskConfiguration(id: id, configuration: LibraryProcessingConfiguration(
            subtitleMode: ChineseSubtitleMode.burnIn.rawValue, targetLanguage: "zh-Hans", subtitleStyle: SubtitleStyle.chineseOnly.rawValue
        )))
        XCTAssertEqual(try current().platformTargetTrack?.languageCode, "zh-Hans")
        XCTAssertEqual(try current().platformTargetUse, .platform)
        XCTAssertEqual(try current().primarySubtitleTrack?.languageCode, "en")
        XCTAssertEqual(try current().subtitleLangs, ["en", "zh-Hans"])

        // A target the video also carries: planned afresh, so it asks.
        XCTAssertTrue(model.updateQueuedTaskConfiguration(id: id, configuration: LibraryProcessingConfiguration(
            subtitleMode: ChineseSubtitleMode.burnIn.rawValue, targetLanguage: "zh-Hant"
        )))
        XCTAssertEqual(try current().platformTargetTrack?.languageCode, "zh-Hant")
        XCTAssertEqual(try current().platformTargetUse, .ask)
        XCTAssertEqual(try current().subtitleLangs, ["en", "zh-Hant"])

        // One it does not carry: nothing to ask, only the source is downloaded.
        XCTAssertTrue(model.updateQueuedTaskConfiguration(id: id, configuration: LibraryProcessingConfiguration(
            subtitleMode: ChineseSubtitleMode.burnIn.rawValue, targetLanguage: "ja"
        )))
        XCTAssertNil(try current().platformTargetTrack)
        XCTAssertEqual(try current().subtitleTracks.map(\.languageCode), ["en"])
        XCTAssertEqual(try current().subtitleLangs, ["en"])
        model.queue.remove(id)
    }

    // MARK: The library

    func testTranslatingAgainWithAIDoesNotRecognizeSpeechAgain() {
        // The quality gate had replaced the site's automatic captions with local recognition.
        let previous = LibraryProcessingConfiguration(
            subtitleMode: ChineseSubtitleMode.burnIn.rawValue,
            subtitleSource: SubtitleSourceKind.localASR.rawValue,
            targetLanguage: "zh-Hans",
            translationSource: PlatformTargetSubtitle.librarySourceValue
        )
        var draft = previous
        draft.translationSource = nil
        let changes = LibraryWorkspaceModel.changedFields(original: previous, draft: draft)
        XCTAssertEqual(changes, [.translationModel])
        let plan = ReprocessPlanner.plan(for: ReprocessRequest(
            sourceVersionID: UUID(), changedFields: changes, configuration: draft, previousConfiguration: previous
        ))
        XCTAssertEqual(plan.steps, [.translate, .burn])
    }

    func testTheCoverSaysQuietlyThatAChoiceIsOpen() {
        var item = pipelineItem(request: makeRequest(use: .ask))
        item.chineseMode = .burnIn
        let localizer = Localizer(language: .zhHans)
        let pending = localizer.t(L.PlatformSubtitles.choicePending)
        XCTAssertEqual(pending, "等你选择字幕来源")

        // Downloading: one more part of the progress line, in the running tone.
        let downloading = card(for: item, localizer: localizer)
        XCTAssertTrue(downloading.activity?.detail.contains(pending) == true, downloading.activity?.detail ?? "")
        XCTAssertEqual(downloading.status.tone, .active)
        XCTAssertNil(downloading.failure)

        // Not started yet: the line under the cover.
        item.stage = .queued
        let queued = card(for: item, localizer: localizer)
        XCTAssertEqual(queued.note, pending)
        XCTAssertEqual(queued.status.tone, .normal)

        // Answered: nothing more to say.
        item.request = item.request.withPlatformTargetUse(.platform)
        XCTAssertNil(card(for: item, localizer: localizer).note)
        item.stage = .downloading
        XCTAssertFalse(card(for: item, localizer: localizer).activity?.detail.contains(pending) == true)
    }

    private func card(for item: PipelineItem, localizer: Localizer) -> ItemCard {
        let now = Date(timeIntervalSince1970: 100)
        let processing = LibraryWorkspaceModel.recordedProcessing(for: item, at: now)
        let library = LibraryItem(title: item.title, versions: [LibraryVersion(number: 1, processing: processing)])
        return BrowseModel.card(
            for: library, processing: processing, details: LibraryWorkspaceModel.liveDetails(for: item), localizer: localizer
        )
    }

    // MARK: The command line, again

    func testTheCommandLineListsTheFallbackItMayPayFor() throws {
        let link = "https://www.youtube.com/watch?v=abc"
        var settings = GlossFixtures.settings()
        settings.translationTargetLanguage = "zh-Hans"
        XCTAssertTrue(PipelineRunner.translationCostsMoney(settings))
        let paid = try CLIRunOptions.parse([link, "--state-dir", "/s", "--choice", "burn", "--platform-subtitles", "use", "--allow-paid"])
        let plan = CLIRunPlanner.plan(options: paid, settings: settings, localRecognitionReady: false, cloudRecognitionConfigured: false)
        XCTAssertEqual(plan.paidStages, ["translation"])
        XCTAssertNil(plan.blocker)

        let target = PlatformTargetSubtitle.marked(track("zh-Hans", .manual), use: .platform)
        XCTAssertFalse(CLIRunSession.wouldPayToTranslate(mode: .burnIn, tracks: [track("en", .manual), target], targetLanguage: "zh-Hans"))
        XCTAssertTrue(CLIRunSession.wouldPayToTranslate(mode: .burnIn, tracks: [track("en", .manual)], targetLanguage: "zh-Hans"))
        XCTAssertFalse(
            CLIRunSession.wouldPayToTranslate(mode: .burnIn, tracks: [track("zh-Hans", .manual)], targetLanguage: "zh-Hans"),
            "The source already is the target: nothing is translated, so nothing is refused"
        )
        XCTAssertFalse(CLIRunSession.wouldPayToTranslate(mode: .burnOriginal, tracks: [track("en", .manual)], targetLanguage: "zh-Hans"))
    }

    // MARK: Fixtures

    private func makeRunner(
        translator: CountingTranslator,
        burner: RecordingBurner = RecordingBurner(),
        pick: GlossFakeTextSender = GlossFakeTextSender { _ in "" },
        notifier: (any QueueCompletionNotifying)? = nil
    ) -> PipelineRunner {
        let runner = PipelineRunner(
            engine: NoDownloadEngine(),
            completionNotifier: notifier,
            makeTranslator: { _ in translator },
            makeBurner: { burner },
            needsHEVCRelabel: { _ in false }
        )
        runner.availableCapacity = { _ in nil }
        runner.glossStage = GlossStage(
            pickSender: pick.send,
            searchSender: GlossFakeSearchSender { _ in GlossFixtures.searchReply() }.send
        )
        return runner
    }

    private func makeRequest(use: PlatformTargetSubtitleUse, aiFallback: Bool = true) -> DownloadRequest {
        let source = SubtitleChoice(languageCode: "en", label: "English", sourceKind: .manual, provider: "youtube")
        let target = PlatformTargetSubtitle.marked(
            SubtitleChoice(languageCode: "zh-Hans", label: "Chinese (Simplified)", sourceKind: .manual, provider: "youtube"),
            use: use,
            aiFallbackAllowed: aiFallback
        )
        return DownloadRequest(
            url: "https://www.youtube.com/watch?v=abc",
            videoID: "abc",
            formatID: "best",
            subtitleLangs: ["en", "zh-Hans"],
            autoSubtitleLangs: [],
            subtitleTracks: [source, target],
            primarySubtitleTrackID: source.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .autoBest,
            destinationDirectory: directory,
            preferredTitle: "video"
        )
    }

    private func enqueue(
        in runner: PipelineRunner,
        use: PlatformTargetSubtitleUse,
        mode: ChineseSubtitleMode,
        settings: AppSettings,
        chinese: String? = Fixture.chinese,
        aiFallback: Bool = true
    ) throws -> UUID {
        let video = directory.appendingPathComponent("video.mp4")
        try Data().write(to: video)
        let english = directory.appendingPathComponent("video.en.srt")
        try Fixture.english.write(to: english, atomically: true, encoding: .utf8)
        var files = [video, english]
        if let chinese {
            let file = directory.appendingPathComponent("video.zh-Hans.srt")
            try chinese.write(to: file, atomically: true, encoding: .utf8)
            files.append(file)
        }
        let request = makeRequest(use: use, aiFallback: aiFallback)
        return runner.enqueueReprocess(
            info: VideoInfo(
                sourceURL: request.url, videoID: request.videoID, title: "video", durationText: nil,
                thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
            ),
            request: request,
            chineseMode: mode,
            settings: settings,
            existingFiles: files,
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            startImmediately: false
        )
    }

    private func pipelineItem(request: DownloadRequest, settings: AppSettings = GlossFixtures.settings()) -> PipelineItem {
        let info = VideoInfo(
            sourceURL: request.url, videoID: request.videoID, title: "video", durationText: "0:20",
            thumbnailURL: nil, uploader: nil,
            formats: [FormatChoice(id: "best", label: "Best", estimatedBytes: 1_000)], subtitles: []
        )
        let plan = QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: false)
        return PipelineItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: info.title,
            thumbnailURL: nil,
            info: info,
            request: request,
            chineseMode: .srtOnly,
            settings: settings,
            stage: .downloading,
            progress: nil,
            overallProgress: nil,
            speedText: nil,
            remainingSeconds: nil,
            progressPhase: nil,
            progressPlan: plan,
            workPlan: TaskWorkPlan(queuePlan: plan),
            statusText: nil,
            resultFiles: [],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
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

// MARK: - Fixtures and fakes

/// The first lines of a real video's uploaded English and Simplified Chinese subtitles:
/// the Chinese track runs about 30 ms later and opens with a line of its own.
private enum Fixture {
    static let english = """
    1
    00:00:02,085 --> 00:00:03,420
    (envelope rips)

    2
    00:00:03,420 --> 00:00:04,254
    (letters clattering)

    3
    00:00:04,254 --> 00:00:05,088
    - Okay.

    4
    00:00:11,219 --> 00:00:12,387
    Hey.

    5
    00:00:12,387 --> 00:00:14,431
    - Hey.
    - I got your package,

    6
    00:00:14,431 --> 00:00:17,267
    and I'm not sure what I'm
    doing here or looking at,

    7
    00:00:17,267 --> 00:00:18,685
    or what I'm supposed to do next.

    """

    static let chinese = """
    1
    00:00:00,000 --> 00:00:02,117
    （轻柔的音乐）

    2
    00:00:02,117 --> 00:00:03,440
    （撕开信封的声音）

    3
    00:00:03,440 --> 00:00:04,273
    （信件碰撞的声音）

    4
    00:00:04,273 --> 00:00:05,106
    ——好的。

    5
    00:00:11,250 --> 00:00:12,420
    嘿。——

    6
    00:00:12,420 --> 00:00:14,460
    嘿。——我收到你的包裹了，

    7
    00:00:14,460 --> 00:00:17,310
    但我不知道我在这里做什么，也不知道

    8
    00:00:17,310 --> 00:00:18,720
    我在看什么，也不知道接下来该做什么。——

    """
}

/// Counts translations; each writes a translated subtitle as the real translator names it.
private final class CountingTranslator: SubtitleTranslator, @unchecked Sendable {
    private let lock = NSLock()
    private var received: [URL] = []
    var calls: Int { lock.withLock { received.count } }
    var sources: [URL] { lock.withLock { received } }

    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        lock.withLock { received.append(srtFile) }
        let output = srtFile.deletingPathExtension().appendingPathExtension("zh-Hans.srt")
        try "1\n00:00:02,085 --> 00:00:03,420\nAI 译文\n".write(to: output, atomically: true, encoding: .utf8)
        progress(1)
        return output
    }
}

/// Keeps which subtitle each burn was given.
private final class RecordingBurner: SubtitleBurner, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [URL] = []
    var subtitles: [URL] { lock.withLock { seen } }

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
        lock.withLock { seen.append(subtitle) }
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

@MainActor
private final class NoticeRecorder: QueueCompletionNotifying {
    var received: [QueueCompletionNotification] = []
    func queueDidComplete(_ notification: QueueCompletionNotification) { received.append(notification) }
}
