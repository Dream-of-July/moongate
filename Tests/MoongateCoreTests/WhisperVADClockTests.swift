import Foundation
import XCTest
@testable import MoongateCore

/// `--vad` puts whisper.cpp token times on a shortened clock while segment times stay on the
/// video's clock. All data here is synthetic.
final class WhisperVADClockTests: XCTestCase {
    /// Speech at 1.00–2.50, 4.00–5.20, 9.00–9.80. Shortened clock (0.10 s overlap after every
    /// segment but the last, 0.10 s inserted silence): 0.00–1.60, 1.70–3.00, 3.10–3.90.
    private let threeSegments = [
        WhisperVADTimeline.SpeechSegment(startSeconds: 1.00, endSeconds: 2.50),
        WhisperVADTimeline.SpeechSegment(startSeconds: 4.00, endSeconds: 5.20),
        WhisperVADTimeline.SpeechSegment(startSeconds: 9.00, endSeconds: 9.80)
    ]

    func testTimelineRebuildsWhisperCppTable() {
        let timeline = WhisperVADTimeline(speechSegments: threeSegments)
        XCTAssertEqual(timeline.chunks.count, 3)
        XCTAssertEqual(timeline.chunks[0].processedStart, 0.00, accuracy: 1e-9)
        XCTAssertEqual(timeline.chunks[0].processedEnd, 1.60, accuracy: 1e-9)
        XCTAssertEqual(timeline.chunks[1].processedStart, 1.70, accuracy: 1e-9)
        XCTAssertEqual(timeline.chunks[1].processedEnd, 3.00, accuracy: 1e-9)
        XCTAssertEqual(timeline.chunks[2].processedStart, 3.10, accuracy: 1e-9)
        XCTAssertEqual(timeline.chunks[2].processedEnd, 3.90, accuracy: 1e-9)
        XCTAssertEqual(timeline.removedSeconds, 5.90, accuracy: 1e-9)
    }

    func testTimelineMapsInsideChunksOverlapAndInsertedSilence() {
        let timeline = WhisperVADTimeline(speechSegments: threeSegments)
        // Inside a chunk: whisper.cpp's linear map.
        XCTAssertEqual(timeline.originalSeconds(processed: 0.80, edge: .start), 1.75, accuracy: 1e-9)
        XCTAssertEqual(timeline.originalSeconds(processed: 3.50, edge: .start), 9.40, accuracy: 1e-9)
        // The overlap tail of chunk 0 still maps linearly inside the chunk.
        XCTAssertEqual(timeline.originalSeconds(processed: 1.55, edge: .end), 1.0 + 1.55 / 1.60 * 1.5, accuracy: 1e-9)
        // Inserted silence: a start snaps forward to the next speech, an end back to the last.
        XCTAssertEqual(timeline.originalSeconds(processed: 1.65, edge: .start), 4.00, accuracy: 1e-9)
        XCTAssertEqual(timeline.originalSeconds(processed: 1.65, edge: .end), 2.50, accuracy: 1e-9)
        // Outside the table: shifted by the nearest chunk.
        XCTAssertEqual(timeline.originalSeconds(processed: 4.00, edge: .end), 9.90, accuracy: 1e-9)
        XCTAssertEqual(WhisperVADTimeline(speechSegments: []).originalSeconds(processed: 2.0, edge: .start), 2.0)
    }

    func testSpanEndPastItsStartChunkSnapsToThatChunksSpeechEnd() {
        let timeline = WhisperVADTimeline(speechSegments: threeSegments)
        // A token starting in chunk 1 whose end lies inside chunk 2 (t1 = the next token's t0):
        // it ends where chunk 1's speech ends, not across the removed 3.8 s of silence.
        XCTAssertEqual(timeline.originalSeconds(processedEnd: 3.15, spanStart: 2.80), 5.20, accuracy: 1e-9)
        XCTAssertEqual(timeline.originalSeconds(processed: 3.15, edge: .end), 9.05, accuracy: 1e-9)
        // Inside its own chunk, or in the last chunk: the plain map.
        XCTAssertEqual(timeline.originalSeconds(processedEnd: 2.90, spanStart: 2.80), timeline.originalSeconds(processed: 2.90, edge: .end), accuracy: 1e-9)
        XCTAssertEqual(timeline.originalSeconds(processedEnd: 3.50, spanStart: 3.20), 9.40, accuracy: 1e-9)
        // A start in the inserted silence belongs to the next chunk.
        XCTAssertEqual(timeline.chunkIndex(processedStart: 1.65), 1)
        XCTAssertEqual(timeline.originalSeconds(processedEnd: 2.00, spanStart: 1.65), timeline.originalSeconds(processed: 2.00, edge: .end), accuracy: 1e-9)
        XCTAssertNil(WhisperVADTimeline(speechSegments: []).chunkIndex(processedStart: 1))
    }

    func testTimelineRoundsToCentiseconds() {
        let timeline = WhisperVADTimeline(speechSegments: [
            .init(startSeconds: 1.004, endSeconds: 2.496),
            .init(startSeconds: 4.0, endSeconds: 5.0)
        ])
        XCTAssertEqual(timeline.chunks[0].originalStart, 1.00, accuracy: 1e-9)
        XCTAssertEqual(timeline.chunks[0].originalEnd, 2.50, accuracy: 1e-9)
    }

    func testSpeechSegmentsFromLogIgnoreOtherLinesBadNumbersAndSortLater() {
        let lines = [
            "whisper_init_from_file: loading model",
            "whisper_vad_segments_from_probs: VAD segment 1: start = 4.00, end = 5.20 (duration: 1.20)",
            "whisper_vad_segments_from_probs: VAD segment 0: start = 1.00, end = 2.50 (duration: 1.50)",
            "whisper_vad_segments_from_probs: VAD segment 2: start = x.y, end = 9.80 (duration: 0.80)",
            "whisper_vad_segments_from_probs: VAD segment 3: start = 9.00, end = 8.00",
            "whisper_vad_segments_from_probs: VAD segment 4: start = 9.00, end = 9.80 (duration: 0.80)",
            "progress = 50%"
        ]
        let segments = WhisperVADTimeline.speechSegments(fromLog: lines)
        XCTAssertEqual(segments.map(\.startSeconds), [4.00, 1.00, 9.00])
        // Out of order in the log, in order in the table.
        XCTAssertEqual(WhisperVADTimeline(speechSegments: segments), WhisperVADTimeline(speechSegments: threeSegments))
    }

    func testClockCheckVerdicts() {
        let timeline = WhisperVADTimeline(speechSegments: threeSegments)
        let shortened = [
            WhisperVADClockCheck.Anchor(segmentStart: 1.00, firstTokenStart: 0.00),
            WhisperVADClockCheck.Anchor(segmentStart: 4.00, firstTokenStart: 1.70),
            WhisperVADClockCheck.Anchor(segmentStart: 9.00, firstTokenStart: 3.10)
        ]
        XCTAssertEqual(WhisperVADClockCheck.verdict(anchors: shortened, timeline: timeline), .remap)
        let original = [
            WhisperVADClockCheck.Anchor(segmentStart: 1.00, firstTokenStart: 1.02),
            WhisperVADClockCheck.Anchor(segmentStart: 4.00, firstTokenStart: 4.05),
            WhisperVADClockCheck.Anchor(segmentStart: 9.00, firstTokenStart: 9.00)
        ]
        XCTAssertEqual(WhisperVADClockCheck.verdict(anchors: original, timeline: timeline), .alreadyOriginal)
        XCTAssertEqual(WhisperVADClockCheck.verdict(anchors: [], timeline: timeline), .inconclusive)
        XCTAssertEqual(WhisperVADClockCheck.verdict(anchors: shortened, timeline: WhisperVADTimeline(speechSegments: [])), .inconclusive)
    }

    // MARK: Parser

    /// Segment offsets on the video's clock, token offsets and t_dtw on the shortened one: what
    /// whisper.cpp 1.8.6 writes with `--vad`.
    static let shortenedClockJSON = """
    {
      "result": { "language": "en" },
      "transcription": [
        { "text": " alpha beta", "offsets": { "from": 1000, "to": 2500 },
          "tokens": [
            { "text": " alpha", "offsets": { "from": 0, "to": 700 }, "t_dtw": 5 },
            { "text": " beta", "offsets": { "from": 700, "to": 1500 }, "t_dtw": 75 }
          ] },
        { "text": " gamma delta", "offsets": { "from": 4000, "to": 5200 },
          "tokens": [
            { "text": " gamma", "offsets": { "from": 1700, "to": 2300 }, "t_dtw": 172 },
            { "text": " delta", "offsets": { "from": 2300, "to": 2900 }, "t_dtw": 232 }
          ] },
        { "text": " epsilon", "offsets": { "from": 9000, "to": 9800 },
          "tokens": [
            { "text": " epsilon", "offsets": { "from": 3100, "to": 3800 }, "t_dtw": 312 }
          ] }
      ]
    }
    """

    private func vadRequest() -> ASRRequest {
        ASRRequest(
            audioURL: URL(fileURLWithPath: "/tmp/a.wav"),
            languageCode: "en",
            modelID: "whisper.cpp:large-v3-turbo-q5_0",
            vadEnabled: true,
            wordTimestamps: true,
            dtwTokenTimestamps: true
        )
    }

    func testParserPutsWordTimesBackOnTheVideosClockBeforeDTW() throws {
        let transcript = try WhisperCppJSONTranscriptParser().parse(
            data: Data(Self.shortenedClockJSON.utf8),
            request: vadRequest(),
            transcriptID: "vad",
            vadTimeline: WhisperVADTimeline(speechSegments: threeSegments)
        )
        XCTAssertEqual(transcript.words.map(\.text), ["alpha", "beta", "gamma", "delta", "epsilon"])
        XCTAssertEqual(transcript.words[0].startSeconds, 1.0 + 0.05 / 1.6 * 1.5, accuracy: 1e-6)
        XCTAssertEqual(transcript.words[2].startSeconds, 4.0 + 0.02 / 1.3 * 1.2, accuracy: 1e-6)
        XCTAssertEqual(transcript.words[4].startSeconds, 9.02, accuracy: 1e-6)
        // DTW end = next word's DTW start, on the video's clock: beta ends at the speech end
        // (capped by its own acoustic span), never across the removed 1.5 s of silence.
        XCTAssertLessThanOrEqual(transcript.words[1].endSeconds, 2.5 + 1e-6)
        XCTAssertEqual(transcript.backendDiagnostics["wordClock"], "vadRemapped")
        XCTAssertEqual(transcript.backendDiagnostics["vadSpeechSegments"], "3")
        assertClockConsistent(transcript)
    }

    /// A segment running across a chunk boundary: the last word before the pause ends where the
    /// next word starts, inside the next chunk. It must end at the speech end, leaving the pause.
    func testParserKeepsTheLastWordBeforeAPauseOutOfThePause() throws {
        let json = """
        {
          "result": { "language": "en" },
          "transcription": [
            { "text": " alpha", "offsets": { "from": 1000, "to": 2500 },
              "tokens": [ { "text": " alpha", "offsets": { "from": 0, "to": 1500 } } ] },
            { "text": " gamma delta epsilon", "offsets": { "from": 4000, "to": 9800 },
              "tokens": [
                { "text": " gamma", "offsets": { "from": 1700, "to": 2300 } },
                { "text": " delta", "offsets": { "from": 2300, "to": 3150 } },
                { "text": " epsilon", "offsets": { "from": 3150, "to": 3800 } }
              ] }
          ]
        }
        """
        let transcript = try WhisperCppJSONTranscriptParser().parse(
            data: Data(json.utf8),
            request: vadRequest(),
            transcriptID: "vad",
            vadTimeline: WhisperVADTimeline(speechSegments: threeSegments)
        )
        XCTAssertEqual(transcript.words.map(\.text), ["alpha", "gamma", "delta", "epsilon"])
        XCTAssertEqual(transcript.words[2].endSeconds, 5.20, accuracy: 1e-6)
        XCTAssertGreaterThan(transcript.words[3].startSeconds - transcript.words[2].endSeconds, 3.5)
    }

    /// The regression guard: with VAD on, every segment's first word starts where the segment does.
    func testWithVADWordTimesAgreeWithSegmentTimes() throws {
        let transcript = try WhisperCppJSONTranscriptParser().parse(
            data: Data(Self.shortenedClockJSON.utf8),
            request: vadRequest(),
            transcriptID: "vad",
            vadTimeline: WhisperVADTimeline(speechSegments: WhisperVADTimeline.speechSegments(fromLog: [
                "whisper_vad_segments_from_probs: VAD segment 0: start = 1.00, end = 2.50 (duration: 1.50)",
                "whisper_vad_segments_from_probs: VAD segment 1: start = 4.00, end = 5.20 (duration: 1.20)",
                "whisper_vad_segments_from_probs: VAD segment 2: start = 9.00, end = 9.80 (duration: 0.80)"
            ]))
        )
        assertClockConsistent(transcript)
    }

    func testParserLeavesTokensAloneWhenTheyAlreadyAgree() throws {
        let original = """
        {
          "result": { "language": "en" },
          "transcription": [
            { "text": " alpha", "offsets": { "from": 1000, "to": 2500 },
              "tokens": [ { "text": " alpha", "offsets": { "from": 1000, "to": 2400 } } ] },
            { "text": " gamma", "offsets": { "from": 4000, "to": 5200 },
              "tokens": [ { "text": " gamma", "offsets": { "from": 4000, "to": 5100 } } ] }
          ]
        }
        """
        let transcript = try WhisperCppJSONTranscriptParser().parse(
            data: Data(original.utf8),
            request: vadRequest(),
            transcriptID: "vad",
            vadTimeline: WhisperVADTimeline(speechSegments: threeSegments)
        )
        XCTAssertEqual(transcript.words.map(\.startSeconds), [1.0, 4.0])
        XCTAssertEqual(transcript.backendDiagnostics["wordClock"], "alreadyOriginal")
    }

    func testParserWithoutTimelineIsUnchanged() throws {
        let parser = WhisperCppJSONTranscriptParser()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let plain = try parser.parse(data: Data(Self.shortenedClockJSON.utf8), request: vadRequest(), transcriptID: "x", createdAt: date)
        XCTAssertNil(plain.backendDiagnostics["wordClock"])
        XCTAssertNil(plain.backendDiagnostics["vadSpeechSegments"])
        XCTAssertEqual(plain.words[0].startSeconds, 0.05, accuracy: 1e-9)
        // VAD ran but logged no segments (another whisper.cpp log format): words as decoded.
        let empty = try parser.parse(
            data: Data(Self.shortenedClockJSON.utf8), request: vadRequest(), transcriptID: "x", createdAt: date,
            vadTimeline: WhisperVADTimeline(speechSegments: [])
        )
        XCTAssertEqual(empty.words, plain.words)
        XCTAssertEqual(empty.backendDiagnostics["wordClock"], "asDecoded")
        XCTAssertEqual(empty.backendDiagnostics["vadSpeechSegments"], "0")
    }

    private func assertClockConsistent(_ transcript: ASRTranscript, file: StaticString = #filePath, line: UInt = #line) {
        var wordIndex = 0
        for segment in transcript.segments {
            while wordIndex < transcript.words.count, transcript.words[wordIndex].startSeconds < segment.startSeconds - 0.25 {
                XCTFail("word \(wordIndex) at \(transcript.words[wordIndex].startSeconds) before segment at \(segment.startSeconds)", file: file, line: line)
                wordIndex += 1
            }
            guard wordIndex < transcript.words.count else { break }
            XCTAssertEqual(transcript.words[wordIndex].startSeconds, segment.startSeconds, accuracy: 0.25, file: file, line: line)
            while wordIndex < transcript.words.count, transcript.words[wordIndex].startSeconds <= segment.endSeconds + 0.25 {
                wordIndex += 1
            }
        }
    }

    // MARK: Recognizer

    func testRecognizerMapsWithTheLastAttemptsVADLines() async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("moongate-vad-clock-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: directory) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let audio = directory.appendingPathComponent("audio.wav")
        let model = directory.appendingPathComponent("ggml-test.bin")
        let vadModel = directory.appendingPathComponent("ggml-silero.bin")
        let runtime = directory.appendingPathComponent("whisper-cli")
        try Data("audio fixture".utf8).write(to: audio)
        try Data("model fixture".utf8).write(to: model)
        try Data("vad fixture".utf8).write(to: vadModel)
        try Data("#!/bin/sh\n".utf8).write(to: runtime)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runtime.path)

        let json = Self.shortenedClockJSON
        let runner = VADLineCommandRunner { plan, onLine in
            XCTAssertTrue(plan.usesVAD)
            if !plan.arguments.contains("--no-gpu") {
                // A first attempt that fails: its (different) segments must not be used.
                onLine("whisper_vad_segments_from_probs: VAD segment 0: start = 50.00, end = 60.00 (duration: 10.00)")
                return ASRCommandResult(status: 1, stderrTail: "ggml_metal_buffer_init: error: failed to allocate buffer")
            }
            onLine("whisper_vad_segments_from_probs: VAD segment 0: start = 1.00, end = 2.50 (duration: 1.50)")
            onLine("whisper_print_progress_callback: progress =  50%")
            onLine("whisper_vad_segments_from_probs: VAD segment 1: start = 4.00, end = 5.20 (duration: 1.20)")
            onLine("whisper_vad_segments_from_probs: VAD segment 2: start = 9.00, end = 9.80 (duration: 0.80)")
            try FileManager.default.createDirectory(at: plan.outputJSONURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(json.utf8).write(to: plan.outputJSONURL)
            return ASRCommandResult(status: 0, stderrTail: "")
        }
        let recognizer = WhisperCppSpeechRecognizer(
            runtime: ASRRuntimeInfo(executableURL: runtime),
            modelURL: model,
            outputDirectoryURL: directory.appendingPathComponent("out", isDirectory: true),
            commandRunner: runner
        )
        let transcript = try await recognizer.transcribe(
            ASRRequest(
                audioURL: audio, languageCode: "en", modelID: "whisper.cpp:test",
                vadEnabled: true, vadModelPath: vadModel.path, wordTimestamps: true
            )
        ) { _ in }
        XCTAssertEqual(runner.callCount, 2)
        XCTAssertEqual(transcript.backendDiagnostics["wordClock"], "vadRemapped")
        XCTAssertEqual(transcript.words.first?.startSeconds ?? 0, 1.0, accuracy: 0.25)
        assertClockConsistent(transcript)
    }

    func testVADClockConstantsMatchCrossPlatformFixture() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/whisper-timing-constants.json")
        let fixture = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let clock = try XCTUnwrap(fixture["vadClock"] as? [String: Any])
        func value(_ key: String) throws -> Double { try XCTUnwrap((clock[key] as? NSNumber)?.doubleValue, key) }
        XCTAssertEqual(WhisperVADTimeline.defaultOverlapSeconds, try value("overlapSeconds"))
        XCTAssertEqual(WhisperVADTimeline.insertedSilenceSeconds, try value("insertedSilenceSeconds"))
        XCTAssertEqual(WhisperVADClockCheck.agreementToleranceSeconds, try value("agreementToleranceSeconds"))
        XCTAssertEqual(LocalASRTranscriptClock.driftToleranceSeconds, try value("transcriptDriftToleranceSeconds"))
        XCTAssertEqual(LocalASRSubtitleClockRepair.minimumRemovedSeconds, try value("repairMinimumRemovedSeconds"))
        XCTAssertEqual(LocalASRSubtitleClockRepair.shortenedClockSlackSeconds, try value("repairShortenedClockSlackSeconds"))
        XCTAssertEqual(LocalASRSubtitleClockRepair.speechAgreementSeconds, try value("repairSpeechAgreementSeconds"))
        XCTAssertEqual(LocalASRSubtitleClockRepair.heldEndSpillSeconds, try value("repairHeldEndSpillSeconds"))
    }

    // MARK: Cache key

    func testCacheKeyChangesOnlyForRunsThatUsedVAD() {
        func key(vad: Bool, modelPath: String?, exists: Bool) -> String {
            WhisperCppLocalASRSubtitleGenerator.cacheKey(
                audioSeed: "seed", prompt: nil, recognitionProfile: .speech, maxTextContextTokens: nil,
                backendKind: .whisperCpp, vadEnabled: vad, vadModelPath: modelPath, vadModelExists: exists,
                wordTimestamps: true, dtwTokenTimestamps: true
            )
        }
        // Today's keys, fixed: a cache made without VAD (or with VAD asked for but no model) stays valid.
        XCTAssertEqual(
            key(vad: false, modelPath: nil, exists: false),
            "local-asr:c3ed5be0a0cafccb91877fdb8ca1f68eb6d3b5fa431f5244ebec6e6afa81f089"
        )
        XCTAssertEqual(
            key(vad: true, modelPath: "/m/vad.bin", exists: false),
            "local-asr:1095e491a9b059173dc96cb99914d918316d0858717fbf70c7a9b5686e3a7833"
        )
        // A run that really used VAD no longer finds an entry cached with drifted word times.
        XCTAssertNotEqual(
            key(vad: true, modelPath: "/m/vad.bin", exists: true),
            key(vad: true, modelPath: "/m/vad.bin", exists: false)
        )
    }
}

private final class VADLineCommandRunner: ASRCommandRunner, @unchecked Sendable {
    typealias Handler = @Sendable (WhisperCppCommandPlan, @escaping @Sendable (String) -> Void) async throws -> ASRCommandResult
    private let lock = NSLock()
    private let handler: Handler
    private var calls = 0

    init(handler: @escaping Handler) { self.handler = handler }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func runWhisper(
        plan: WhisperCppCommandPlan,
        control: TaskControlToken?,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> ASRCommandResult {
        lock.lock()
        calls += 1
        lock.unlock()
        return try await handler(plan, onLine)
    }
}
