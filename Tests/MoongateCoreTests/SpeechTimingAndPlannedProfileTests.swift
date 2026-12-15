import Foundation
import XCTest
@testable import MoongateCore

/// Speech onset -0.1 / hold 0.45, the detection pass frozen at 0.2 / 0.7, and the planned
/// profile kept for translation and the lyrics lookup. Synthetic data only.
final class SpeechTimingAndPlannedProfileTests: XCTestCase {
    private func cue(_ index: Int, _ start: Double, _ end: Double, _ text: String, lastTokenEnd: Double? = nil) -> SubtitleCue {
        SubtitleCue(
            index: index,
            start: secondsToSRTTime(start),
            end: secondsToSRTTime(end),
            text: text,
            sourceFragments: [SubtitleCueSourceFragment(startSeconds: start, endSeconds: lastTokenEnd ?? end, text: text)]
        )
    }

    // MARK: Onset and hold

    func testSpeechOnsetIsAlittleEarlierButNeverBeforeThePreviousCueOrZero() {
        let cues = WhisperCueRetimer.retime([
            cue(1, 1.00, 2.00, "first line"),
            cue(2, 4.00, 5.00, "second line"),
            // Starts right where the second one could end: the earlier onset may not overlap it.
            cue(3, 5.50, 6.50, "third line")
        ], transcriptDurationSeconds: 20)
        let starts = cues.compactMap { srtTimeToSeconds($0.start) }
        let ends = cues.compactMap { srtTimeToSeconds($0.end) }
        // The first cue keeps its raw onset (silence before it), as before.
        XCTAssertEqual(starts[0], 1.00, accuracy: 0.0005)
        XCTAssertEqual(starts[1], 3.90, accuracy: 0.0005)
        XCTAssertEqual(starts[2], 5.42, accuracy: 0.0005, "never before the previous cue's end")
        // Hold: last token + 0.45, capped before the next onset.
        XCTAssertEqual(ends[0], 2.45, accuracy: 0.0005)
        XCTAssertEqual(ends[1], 5.42, accuracy: 0.0005, "next onset minus the 0.08 guard")
        XCTAssertEqual(ends[2], 6.95, accuracy: 0.0005)
        XCTAssertEqual(WhisperCueRetimer.retime([cue(1, 0.05, 1.0, "a b")], transcriptDurationSeconds: 5).first?.start, "00:00:00,000")
    }

    func testNegativeOnsetNeverGoesBelowZero() {
        let cues = WhisperCueRetimer.retime([
            cue(1, 0.00, 0.03, "a"),
            cue(2, 0.04, 1.20, "b c")
        ], transcriptDurationSeconds: 5)
        XCTAssertTrue(cues.allSatisfy { (srtTimeToSeconds($0.start) ?? -1) >= 0 })
        let first = cues.compactMap { srtTimeToSeconds($0.end) }.first ?? 0
        XCTAssertGreaterThanOrEqual(srtTimeToSeconds(cues[1].start) ?? 0, first)
    }

    // MARK: Detection stays on its own timing

    /// 24 unpunctuated Latin lines, each 2.47 s of words, 1.8 s apart. Timed 0.2 / 0.7 they
    /// average 2.97 s (talk); timed -0.1 / 0.45 they average 3.02 s with long gaps (lyric-shaped).
    private static let borderlineTalk: ASRTranscript = {
        var words: [ASRWord] = []
        var t = 1.0
        for _ in 0..<24 {
            words.append(ASRWord(text: "alpha", startSeconds: t, endSeconds: t + 0.8, probability: 0.95))
            words.append(ASRWord(text: "beta", startSeconds: t + 0.8, endSeconds: t + 1.6, probability: 0.95))
            words.append(ASRWord(text: "gamma", startSeconds: t + 1.6, endSeconds: t + 2.47, probability: 0.95))
            t += 2.47 + 1.8
        }
        return ASRTranscript(id: "borderline", languageCode: "en", durationSeconds: t + 2, words: words, sourceModelID: "whisper.cpp:test")
    }()

    func testDetectionReadsTheFirstPassTimedTheWayItWasTuned() {
        let transcript = Self.borderlineTalk
        let current = ASRTranscriptMapper.sourceCues(from: transcript, profile: .speech)
        // The shape of cues timed with today's speech values reads as lyrics...
        XCTAssertEqual(SubtitleTimingProfileDetector.detect(fileName: "talk.mp4", cues: current, languageCode: "en"), .lyrics)
        // ...but the profile is detected on the frozen first pass, so it stays speech.
        XCTAssertEqual(ASRTranscriptMapper.detectedTimingProfile(of: transcript, fileName: "talk.mp4"), .speech)
        let planned = ASRTranscriptMapper.plannedSourceCues(from: transcript, fileName: "talk.mp4")
        XCTAssertEqual(planned.profile, .speech)
        XCTAssertEqual(planned.cues.map(\.start), current.map(\.start), "the output uses the current speech values")
    }

    // MARK: The planned profile is kept

    func testPlanRecordKeepsTheProfileAndTranslationUsesIt() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-planned-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheStore = ASRTranscriptCacheStore(directoryURL: directory.appendingPathComponent("cache", isDirectory: true))
        let planStore = LocalASRSourcePlanStore(cacheStore: cacheStore)
        try cacheStore.write(transcript: Self.borderlineTalk, cacheKey: "local-asr:k", audioFingerprint: "sha256:x")

        let video = directory.appendingPathComponent("talk.mp4")
        let (subtitle, profile) = try ASRTranscriptMapper.writePlannedLocalASRSourceSRT(transcript: Self.borderlineTalk, videoURL: video)
        try XCTUnwrap(planStore.recordPlannedSubtitle(
            subtitle, transcriptCacheKey: "local-asr:k", videoFileName: "talk.mp4", audioActivity: nil, timingProfile: profile
        ))
        XCTAssertEqual(planStore.plannedTimingProfile(forSubtitle: subtitle), .speech)

        // Translation: the written cues alone read as lyrics; the planned profile says speech.
        let cues = parseSubtitleCues(try String(contentsOf: subtitle, encoding: .utf8), fileName: subtitle.lastPathComponent)
        XCTAssertTrue(ConfiguredTranslator.looksLikeLocalASRLyrics(fileName: subtitle.lastPathComponent, cues: cues, context: TranslationContext()))
        XCTAssertFalse(ConfiguredTranslator.looksLikeLocalASRLyrics(
            fileName: subtitle.lastPathComponent, cues: cues, context: TranslationContext(sourceTimingProfile: "speech")
        ))

        // Edited since: no record for its bytes, so nothing is claimed.
        try (String(contentsOf: subtitle, encoding: .utf8) + "\n").write(to: subtitle, atomically: true, encoding: .utf8)
        XCTAssertNil(planStore.plannedTimingProfile(forSubtitle: subtitle))
    }

    func testRecordsWrittenBeforeTheProfileWasKeptStillDecode() throws {
        let json = #"{"cuePlannerVersion":2,"sourceSRTSHA256":"a","transcriptCacheKey":"k","transcriptSHA256":"b","videoFileName":"v.mp4","createdAt":"2026-12-01T00:00:00Z"}"#
        let record = try ASRJSON.makeDecoder().decode(LocalASRSourcePlanRecord.self, from: Data(json.utf8))
        XCTAssertNil(record.timingProfile)
        XCTAssertNil(record.audioActivity)
    }

    func testDriftedTranscriptIsNeverReplanned() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-drift-replan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheStore = ASRTranscriptCacheStore(directoryURL: directory.appendingPathComponent("cache", isDirectory: true))
        let planStore = LocalASRSourcePlanStore(cacheStore: cacheStore)
        let drifted = ASRTranscript(
            id: "drifted", languageCode: "en", languageConfidence: nil, durationSeconds: 30,
            words: [
                ASRWord(text: "Hello", startSeconds: 0.2, endSeconds: 0.6, probability: 0.9),
                ASRWord(text: "there.", startSeconds: 0.6, endSeconds: 1.2, probability: 0.9)
            ],
            sourceModelID: "whisper.cpp:test", backendKind: .whisperCpp,
            segments: [ASRSegment(text: "Hello there.", startSeconds: 20.0, endSeconds: 21.2)],
            backendDiagnostics: ["vadRequested": "true"]
        )
        try cacheStore.write(transcript: drifted, cacheKey: "local-asr:d", audioFingerprint: "sha256:y")
        let subtitle = directory.appendingPathComponent("v.local-asr.en.srt")
        let old = "1\n00:00:00,200 --> 00:00:01,900\nHello there.\n\n"
        try old.write(to: subtitle, atomically: true, encoding: .utf8)
        try XCTUnwrap(planStore.recordPlannedSubtitle(
            subtitle, transcriptCacheKey: "local-asr:d", videoFileName: "v.mp4", audioActivity: nil,
            plannerVersion: LocalASRCuePlanner.version - 1
        ))
        XCTAssertEqual(planStore.refreshIfStale(subtitle), .transcriptUnavailable)
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), old)
    }
}
