import Foundation
import XCTest
@testable import MoongateCore
@testable import Moongate

/// Repairing the times of subtitles made from a drifted `--vad` transcript. Synthetic data only.
final class LocalASRClockRepairTests: XCTestCase {
    /// Speech at 1.00–2.50, 4.00–5.20, 9.00–9.80; whisper heard 0.00–1.60, 1.70–3.00, 3.10–3.90.
    private let segments: [WhisperVADTimeline.SpeechSegment] = [
        .init(startSeconds: 1.00, endSeconds: 2.50),
        .init(startSeconds: 4.00, endSeconds: 5.20),
        .init(startSeconds: 9.00, endSeconds: 9.80)
    ]
    private var timeline: WhisperVADTimeline { WhisperVADTimeline(speechSegments: segments) }

    /// On the shortened clock, as a drifted transcript planned it. CRLF and a two-line cue on purpose.
    private let driftedSRT = "1\r\n00:00:00,050 --> 00:00:01,500\r\nalpha beta\r\n\r\n2\r\n00:00:01,720 --> 00:00:02,950\r\ngamma\r\ndelta\r\n\r\n3\r\n00:00:03,120 --> 00:00:03,850\r\nepsilon\r\n"

    // MARK: Transcript drift

    func testTranscriptDriftIsReadFromWordAndSegmentEnds() {
        func transcript(lastWordEnd: Double, diagnostics: [String: String] = ["vadRequested": "true"]) -> ASRTranscript {
            ASRTranscript(
                id: "t", languageCode: "en", languageConfidence: nil, durationSeconds: 9.8,
                words: [ASRWord(text: "a", startSeconds: 0, endSeconds: lastWordEnd, probability: nil)],
                sourceModelID: "whisper.cpp:test", backendKind: .whisperCpp,
                segments: [ASRSegment(text: "a", startSeconds: 1, endSeconds: 9.8)],
                backendDiagnostics: diagnostics
            )
        }
        XCTAssertTrue(LocalASRTranscriptClock.isDrifted(transcript(lastWordEnd: 3.9)))
        XCTAssertFalse(LocalASRTranscriptClock.isDrifted(transcript(lastWordEnd: 9.6)))
        // vadRequested says nothing: VAD only ran when its model was there.
        XCTAssertTrue(LocalASRTranscriptClock.isDrifted(transcript(lastWordEnd: 3.9, diagnostics: [:])))
        // Recognized without VAD (songs, no VAD model): there was no shortened clock.
        XCTAssertFalse(LocalASRTranscriptClock.isDrifted(transcript(lastWordEnd: 3.9, diagnostics: ["vadRequested": "false"])))
        // Parsed after the fix: never drifted.
        XCTAssertFalse(LocalASRTranscriptClock.isDrifted(transcript(lastWordEnd: 3.9, diagnostics: ["wordClock": "alreadyOriginal"])))
    }

    // MARK: Pure file repair

    func testRetimedSRTMovesOnlyTheTimesAndIsIdempotent() throws {
        let repaired = try XCTUnwrap(LocalASRSubtitleClockRepair.retimedSRT(driftedSRT, timeline: timeline))
        let lines = repaired.components(separatedBy: "\n")
        XCTAssertEqual(lines[1], "00:00:01,047 --> 00:00:02,406\r")
        XCTAssertEqual(lines[5], "00:00:04,018 --> 00:00:05,154\r")
        XCTAssertEqual(lines[10], "00:00:09,020 --> 00:00:09,750\r")
        // Every other byte is what it was.
        func untimed(_ text: String) -> [String] { text.components(separatedBy: "\n").filter { !$0.contains("-->") } }
        XCTAssertEqual(untimed(repaired), untimed(driftedSRT))
        // Already on the video's clock: left alone (a second run, or a subtitle retimed by hand).
        XCTAssertNil(LocalASRSubtitleClockRepair.retimedSRT(repaired, timeline: timeline))
    }

    func testAHoldReachingIntoTheNextChunkStaysBeforeTheRemovedPause() {
        // Speech 4.00–5.20 (shortened 1.70–3.00), next speech 9.00 (shortened 3.10). The old 0.7 s
        // hold put this cue's end 0.15 s into the next chunk: it ends 0.25 s after its speech,
        // not at 9.15 s across the whole pause.
        let held = LocalASRSubtitleClockRepair.retimed(start: 1.72, end: 3.25, timeline: timeline)
        XCTAssertEqual(held.start, 4.018, accuracy: 1e-9)
        XCTAssertEqual(held.end, 5.45, accuracy: 1e-9)
        // A cue that really runs on into the next speech still ends there.
        let spanning = LocalASRSubtitleClockRepair.retimed(start: 2.50, end: 3.85, timeline: timeline)
        XCTAssertEqual(spanning.end, 9.75, accuracy: 1e-9)
        // A hold that only reaches the inserted silence: the speech end, as before.
        XCTAssertEqual(LocalASRSubtitleClockRepair.retimed(start: 1.72, end: 3.05, timeline: timeline).end, 5.2, accuracy: 1e-9)
    }

    func testRetimedSRTLeavesSubtitlesThatAreNotOnTheShortenedClock() {
        let onVideoClock = "1\n00:00:01,050 --> 00:00:02,400\nalpha\n\n2\n00:00:04,020 --> 00:00:05,100\ngamma\n\n3\n00:00:09,020 --> 00:00:09,750\nepsilon\n"
        XCTAssertNil(LocalASRSubtitleClockRepair.retimedSRT(onVideoClock, timeline: timeline))
        // Too little silence removed to matter.
        let short = WhisperVADTimeline(speechSegments: [.init(startSeconds: 0, endSeconds: 2), .init(startSeconds: 2.3, endSeconds: 4)])
        XCTAssertNil(LocalASRSubtitleClockRepair.retimedSRT(driftedSRT, timeline: short))
        XCTAssertNil(LocalASRSubtitleClockRepair.retimedSRT("", timeline: timeline))
    }

    func testRetimedDocumentKeepsTextAndCorrectionsAndMovesGlosses() throws {
        let revision = SubtitleDocument.Revision(original: "Gamma!", editedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let document = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0.05, end: 1.5, original: "alpha beta", translation: "甲乙"),
            .init(start: 1.72, end: 2.95, original: "gamma delta", translation: "丙丁", revision: revision),
            .init(start: 3.12, end: 3.85, original: "epsilon", translation: "戊")
        ])
        let result = try XCTUnwrap(LocalASRSubtitleClockRepair.retimedDocument(document, timeline: timeline))
        XCTAssertEqual(result.document.cues.map(\.start), [1.047, 4.018, 9.02])
        XCTAssertEqual(result.document.cues.map(\.shownOriginal), ["alpha beta", "Gamma!", "epsilon"])
        XCTAssertEqual(result.document.cues[1].revision, revision)
        XCTAssertEqual(result.document.style, .bilingual)
        XCTAssertNil(LocalASRSubtitleClockRepair.retimedDocument(result.document, timeline: timeline))

        let gloss = ScreenTextDocument.Gloss(
            id: "g", term: "delta", gloss: "a letter", cueKey: SubtitleDocument.CueKey(index: 1, start: 1.72), verified: true
        )
        let screenText = ScreenTextDocument(targetLanguage: "zh-Hans", glosses: [gloss])
        let moved = try XCTUnwrap(LocalASRSubtitleClockRepair.retimedGlosses(screenText, keys: result.keys))
        XCTAssertEqual(moved.glosses[0].cueKey, SubtitleDocument.CueKey(index: 1, start: 4.018))
        XCTAssertEqual(result.document.index(of: moved.glosses[0].cueKey), 1)
    }

    // MARK: The generator

    func testGeneratorRepairsSourceTranslationAndDocumentOnceWithoutRecognition() async throws {
        let fixture = try Fixture(drifted: true)
        defer { fixture.cleanUp() }
        let source = try fixture.write(driftedSRT, as: "clip.local-asr.en.srt")
        let translated = try fixture.write(driftedSRT, as: "clip.local-asr.en.zh-Hans.srt")
        let documentURL = SubtitleDocument.sidecarURL(forTranslatedSubtitle: translated)
        try SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0.05, end: 1.5, original: "alpha beta", translation: "甲乙"),
            .init(start: 1.72, end: 2.95, original: "gamma\ndelta", translation: "丙丁"),
            .init(start: 3.12, end: 3.85, original: "epsilon", translation: "戊")
        ]).encodedData().write(to: documentURL)

        let first = await fixture.generator.repairDriftedSubtitleClock(
            videoFile: fixture.video, languageCode: "en", sourceSubtitle: source, subtitles: [translated], control: nil
        )
        XCTAssertEqual(first.status, .repaired)
        XCTAssertEqual(Set(first.repairedFiles.map(\.lastPathComponent)), [source.lastPathComponent, translated.lastPathComponent, documentURL.lastPathComponent])
        XCTAssertEqual(fixture.runner.callCount, 1)
        XCTAssertEqual(fixture.recognizer.callCount, 0)
        let repairedSource = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(repairedSource.contains("00:00:09,020 --> 00:00:09,750"))
        let document = try XCTUnwrap(SubtitleDocument.decode(Data(contentsOf: documentURL)))
        XCTAssertEqual(document.cues.map(\.start), [1.047, 4.018, 9.02])

        // Until the library has recorded it (a failed write, a quit in between), it is reported
        // again, with no work, so the burned video still gets its "lacks the new times" mark.
        let unmarked = await fixture.generator.repairDriftedSubtitleClock(
            videoFile: fixture.video, languageCode: "en", sourceSubtitle: source, subtitles: [translated], control: nil
        )
        XCTAssertEqual(unmarked, LocalASRClockRepairResult(status: .repaired))
        XCTAssertEqual(fixture.runner.callCount, 1)
        XCTAssertTrue(try String(contentsOf: source, encoding: .utf8).contains("00:00:09,020 --> 00:00:09,750"))

        // Looked at once: the VAD tool does not run again.
        fixture.generator.confirmSubtitleClockRepair(sourceSubtitle: source)
        let second = await fixture.generator.repairDriftedSubtitleClock(
            videoFile: fixture.video, languageCode: "en", sourceSubtitle: source, subtitles: [translated], control: nil
        )
        XCTAssertEqual(second, .notNeeded)
        XCTAssertEqual(fixture.runner.callCount, 1)
    }

    func testADriftedTwinIsRepairedAfterTheFirstCopy() async throws {
        let fixture = try Fixture(drifted: true)
        defer { fixture.cleanUp() }
        let first = try fixture.write(driftedSRT, as: "clip.local-asr.en.srt")
        // The same video saved again (or a version copied before the repair): the same bytes.
        try FileManager.default.createDirectory(at: fixture.directory.appendingPathComponent("v2"), withIntermediateDirectories: true)
        let twin = try fixture.write(driftedSRT, as: "v2/clip.local-asr.en.srt")
        let a = await fixture.generator.repairDriftedSubtitleClock(
            videoFile: fixture.video, languageCode: "en", sourceSubtitle: first, subtitles: [], control: nil
        )
        XCTAssertEqual(a.status, .repaired)
        fixture.generator.confirmSubtitleClockRepair(sourceSubtitle: first)
        let b = await fixture.generator.repairDriftedSubtitleClock(
            videoFile: fixture.video, languageCode: "en", sourceSubtitle: twin, subtitles: [], control: nil
        )
        XCTAssertEqual(b.repairedFiles.map(\.lastPathComponent), [twin.lastPathComponent])
        XCTAssertEqual(try String(contentsOf: twin, encoding: .utf8), try String(contentsOf: first, encoding: .utf8))
    }

    func testAudioExtractedOnlyForTheCheckIsRemovedAfterIt() async throws {
        let fixture = try Fixture(drifted: true, hasAudio: false)
        defer { fixture.cleanUp() }
        let source = try fixture.write(driftedSRT, as: "clip.local-asr.en.srt")
        let audio = fixture.generator.audioURL(for: fixture.video, languageCode: "en")
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        let result = await fixture.generator.repairDriftedSubtitleClock(
            videoFile: fixture.video, languageCode: "en", sourceSubtitle: source, subtitles: [], control: nil
        )
        XCTAssertEqual(result.status, .repaired)
        XCTAssertEqual(fixture.extractor.callCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))

        // Audio that was there before (recognition left it) stays.
        let kept = try Fixture(drifted: true)
        defer { kept.cleanUp() }
        let keptSource = try kept.write(driftedSRT, as: "clip.local-asr.en.srt")
        _ = await kept.generator.repairDriftedSubtitleClock(
            videoFile: kept.video, languageCode: "en", sourceSubtitle: keptSource, subtitles: [], control: nil
        )
        XCTAssertEqual(kept.extractor.callCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.generator.audioURL(for: kept.video, languageCode: "en").path))
    }

    func testGeneratorSkipsVADWhenTheCachedTranscriptIsOnTheVideosClock() async throws {
        let fixture = try Fixture(drifted: false)
        defer { fixture.cleanUp() }
        let source = try fixture.write(driftedSRT, as: "clip.local-asr.en.srt")
        let result = await fixture.generator.repairDriftedSubtitleClock(
            videoFile: fixture.video, languageCode: "en", sourceSubtitle: source, subtitles: [], control: nil
        )
        XCTAssertEqual(result, .notNeeded)
        XCTAssertEqual(fixture.runner.callCount, 0)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), driftedSRT)
    }

    func testGeneratorFailsSoftWithoutTheVADTool() async throws {
        let fixture = try Fixture(drifted: true, hasTool: false)
        defer { fixture.cleanUp() }
        let source = try fixture.write(driftedSRT, as: "clip.local-asr.en.srt")
        let result = await fixture.generator.repairDriftedSubtitleClock(
            videoFile: fixture.video, languageCode: "en", sourceSubtitle: source, subtitles: [], control: nil
        )
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), driftedSRT)
    }

    func testVADToolIsFoundNextToTheRuntimeOrInHomebrew() {
        let runtime = URL(fileURLWithPath: "/opt/app/asr/runtime/whisper-cli")
        XCTAssertEqual(
            ComponentLocator.localRecognitionVADTool(nextTo: runtime) { $0 == "/opt/app/asr/runtime/whisper-vad-speech-segments" }?.path,
            "/opt/app/asr/runtime/whisper-vad-speech-segments"
        )
        XCTAssertEqual(
            ComponentLocator.localRecognitionVADTool(nextTo: runtime) { $0 == "/opt/homebrew/bin/whisper-vad-speech-segments" }?.path,
            "/opt/homebrew/bin/whisper-vad-speech-segments"
        )
        XCTAssertNil(ComponentLocator.localRecognitionVADTool(nextTo: runtime) { _ in false })
    }

    // MARK: The library

    func testRepairedTimesMarkAnEarlierBurnedVideoForReburning() throws {
        let version = LibraryVersion(number: 1, processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1, configuration: LibraryProcessingConfiguration(targetLanguage: "zh-Hans")), artifacts: [
            try LibraryArtifact(role: .video, relativePath: "Talk/Talk.mp4"),
            try LibraryArtifact(role: .renderedVideo, relativePath: "Talk/Talk（字幕版）.mp4", modifiedAt: Date(timeIntervalSince1970: 1_000))
        ])
        let item = MoongateCore.LibraryItem(title: "Talk", versions: [version])
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(version))
        let repaired = try XCTUnwrap(SubtitleRevisionMark.recordingRetiming(in: item, versionID: version.id, at: Date(timeIntervalSince1970: 2_000)))
        // The existing "burned video lacks the latest changes" mark, with its re-burn button.
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(repaired.versions[0]))
        XCTAssertEqual(repaired.versions[0].artifacts, version.artifacts)
    }

    func testRestoringEveryCorrectionKeepsTheReburnMarkOfRepairedTimes() throws {
        let version = LibraryVersion(number: 1, processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1, configuration: LibraryProcessingConfiguration(targetLanguage: "zh-Hans")), artifacts: [
            try LibraryArtifact(role: .video, relativePath: "Talk/Talk.mp4"),
            try LibraryArtifact(role: .renderedVideo, relativePath: "Talk/Talk（字幕版）.mp4", modifiedAt: Date(timeIntervalSince1970: 1_000))
        ])
        let item = MoongateCore.LibraryItem(title: "Talk", versions: [version])
        let retimedAt = Date(timeIntervalSince1970: 2_000)
        let repaired = try XCTUnwrap(SubtitleRevisionMark.recordingRetiming(in: item, versionID: version.id, at: retimedAt)).versions[0]
        XCTAssertEqual(repaired.subtitlesRetimedAt, retimedAt)
        // A correction made after the repair, then undone: no cue is revised any more.
        let clean = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0, end: 2, original: "Hello", translation: "你好"),
        ])
        var afterCorrection = repaired
        afterCorrection.subtitlesRevisedAt = Date(timeIntervalSince1970: 3_000)
        let mark = SubtitleRevisionMark.revisedAt(
            after: clean, earliestBefore: Date(timeIntervalSince1970: 3_000), version: afterCorrection,
            now: Date(timeIntervalSince1970: 4_000)
        )
        XCTAssertEqual(mark, retimedAt, "the burned video still has the old times")
        afterCorrection.subtitlesRevisedAt = mark
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(afterCorrection))
        // A burned video made after the repair carries the new times.
        var reburned = repaired
        reburned.artifacts.append(try LibraryArtifact(role: .export, relativePath: "Talk/Talk（导出）.mp4", modifiedAt: Date(timeIntervalSince1970: 2_500)))
        XCTAssertNil(SubtitleRevisionMark.revisedAt(
            after: clean, earliestBefore: Date(timeIntervalSince1970: 3_000), version: reburned,
            now: Date(timeIntervalSince1970: 4_000)
        ))
        // The date is kept in the library file.
        let decoded = try JSONDecoder().decode(LibraryVersion.self, from: JSONEncoder().encode(repaired))
        XCTAssertEqual(decoded.subtitlesRetimedAt, retimedAt)
    }

    @MainActor
    func testOnlyLocalRecognitionSourceSubtitlesAreLookedAt() {
        func language(_ name: String) -> String? {
            LibraryWorkspaceModel.localASRLanguageCode(of: URL(fileURLWithPath: "/l/\(name)"))
        }
        XCTAssertEqual(language("Talk [x].local-asr.ja.srt"), "ja")
        XCTAssertNil(language("Talk [x].local-asr.ja.zh-Hans.srt"))
        XCTAssertNil(language("Talk [x].ja-orig.vtt"))
        XCTAssertNil(language("Talk [x].ja.srt"))
    }

    // MARK: Fixture

    private struct Fixture {
        let directory: URL
        let video: URL
        let generator: WhisperCppLocalASRSubtitleGenerator
        let runner: FakeVADSegmentsRunner
        let recognizer: CountingRecognizer
        let extractor: FakeAudioExtractor

        init(drifted: Bool, hasTool: Bool = true, hasAudio: Bool = true) throws {
            let fm = FileManager.default
            directory = fm.temporaryDirectory.appendingPathComponent("moongate-clock-repair-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            video = directory.appendingPathComponent("clip.mp4")
            try Data("video".utf8).write(to: video)
            let tool = directory.appendingPathComponent("whisper-vad-speech-segments")
            if hasTool {
                try Data("#!/bin/sh\n".utf8).write(to: tool)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            }
            let vadModel = directory.appendingPathComponent("ggml-silero.bin")
            try Data("vad".utf8).write(to: vadModel)
            let cacheStore = ASRTranscriptCacheStore(directoryURL: directory.appendingPathComponent("cache", isDirectory: true))
            runner = FakeVADSegmentsRunner(segments: [
                .init(startSeconds: 1.00, endSeconds: 2.50),
                .init(startSeconds: 4.00, endSeconds: 5.20),
                .init(startSeconds: 9.00, endSeconds: 9.80)
            ])
            recognizer = CountingRecognizer()
            extractor = FakeAudioExtractor()
            generator = WhisperCppLocalASRSubtitleGenerator(
                ffmpegURL: URL(fileURLWithPath: "/usr/bin/false"),
                workDirectoryURL: directory.appendingPathComponent("work", isDirectory: true),
                recognizer: recognizer,
                modelID: "whisper.cpp:test",
                vadModelURL: vadModel,
                audioExtractor: extractor,
                transcriptCacheStore: cacheStore,
                vadToolURL: tool,
                vadSegmentsRunner: runner
            )
            // The audio the old recognition ran on, and its cached transcript.
            let audio = generator.audioURL(for: video, languageCode: "en")
            try fm.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
            let audioBytes = Data("synthetic audio".utf8)
            if hasAudio { try audioBytes.write(to: audio) }
            let transcript = ASRTranscript(
                id: "old", languageCode: "en", languageConfidence: nil, durationSeconds: 9.8,
                words: [
                    ASRWord(text: "alpha", startSeconds: 0.05, endSeconds: 1.4, probability: nil),
                    ASRWord(text: "epsilon", startSeconds: drifted ? 3.12 : 9.02, endSeconds: drifted ? 3.85 : 9.75, probability: nil)
                ],
                sourceModelID: "whisper.cpp:test", backendKind: .whisperCpp,
                segments: [
                    ASRSegment(text: "alpha", startSeconds: 1.0, endSeconds: 2.5),
                    ASRSegment(text: "epsilon", startSeconds: 9.0, endSeconds: 9.8)
                ],
                backendDiagnostics: ["vadRequested": "true"]
            )
            try cacheStore.write(
                transcript: transcript,
                cacheKey: "local-asr:old-unsalted",
                audioFingerprint: "sha256:\(LocalASRClockCheckRecord.sha256(of: audioBytes))",
                languageCode: "en"
            )
        }

        func write(_ text: String, as name: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }
}

private final class FakeVADSegmentsRunner: ASRVADSegmentsRunner, @unchecked Sendable {
    private let lock = NSLock()
    private let segments: [WhisperVADTimeline.SpeechSegment]
    private var calls = 0

    init(segments: [WhisperVADTimeline.SpeechSegment]) { self.segments = segments }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func speechSegments(toolURL: URL, vadModelURL: URL, audioURL: URL, control: TaskControlToken?) async throws -> [WhisperVADTimeline.SpeechSegment] {
        lock.lock()
        calls += 1
        lock.unlock()
        return segments
    }
}

private final class FakeAudioExtractor: ASRAudioExtractor, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func extractAudio(plan: ASRAudioExtractionPlan, control: TaskControlToken?, progress: @escaping @Sendable (ASRProgress) -> Void) async throws -> URL {
        lock.lock()
        calls += 1
        lock.unlock()
        try Data("extracted audio".utf8).write(to: plan.outputURL)
        return plan.outputURL
    }
}

private final class CountingRecognizer: SpeechRecognizer, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func readiness(for request: ASRRequest) async -> ASRReadiness {
        ASRReadiness(status: .ready, modelID: request.modelID, message: "ready")
    }

    func transcribe(_ request: ASRRequest, control: TaskControlToken?, progress: @escaping @Sendable (ASRProgress) -> Void) async throws -> ASRTranscript {
        lock.lock()
        calls += 1
        lock.unlock()
        throw WhisperCppRecognizerError.emptyTranscript
    }
}
