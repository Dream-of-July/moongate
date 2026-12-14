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
        XCTAssertEqual(record.stage, .awaitingConfirmation, "It is kept, so a force quit asks again")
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

    // MARK: Fixtures

    private func makeRunner(
        translator: CountingTranslator,
        burner: RecordingBurner = RecordingBurner(),
        pick: GlossFakeTextSender = GlossFakeTextSender { _ in "" }
    ) -> PipelineRunner {
        let runner = PipelineRunner(
            engine: NoDownloadEngine(),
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
