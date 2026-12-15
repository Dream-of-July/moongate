import XCTest
@testable import MoongateCore

final class LocalASRSourcePlanStoreTests: XCTestCase {
    private var directory: URL!
    private var cacheStore: ASRTranscriptCacheStore!
    private var planStore: LocalASRSourcePlanStore!
    private let cacheKey = "local-asr:plan-store-test"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-plan-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cacheStore = ASRTranscriptCacheStore(directoryURL: directory.appendingPathComponent("cache", isDirectory: true))
        planStore = LocalASRSourcePlanStore(cacheStore: cacheStore)
        try cacheStore.write(transcript: Self.transcript, cacheKey: cacheKey, audioFingerprint: "sha256:test")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private static let transcript = ASRTranscript(
        id: "plan-store-test",
        languageCode: "en",
        durationSeconds: 12,
        words: [
            ASRWord(text: "The", startSeconds: 0.5, endSeconds: 0.7, probability: 0.95),
            ASRWord(text: "first", startSeconds: 0.7, endSeconds: 1.0, probability: 0.95),
            ASRWord(text: "line.", startSeconds: 1.0, endSeconds: 1.4, probability: 0.95),
            ASRWord(text: "Another", startSeconds: 5.0, endSeconds: 5.4, probability: 0.95),
            ASRWord(text: "line", startSeconds: 5.4, endSeconds: 5.7, probability: 0.95),
            ASRWord(text: "here.", startSeconds: 5.7, endSeconds: 6.2, probability: 0.95),
        ],
        sourceModelID: "whisper.cpp:test"
    )

    private static let olderPlannerOutput = "1\n00:00:00,500 --> 00:00:06,200\nThe first line. Another line here.\n\n"

    private var currentPlannerOutput: String {
        serializeSRT(ASRTranscriptMapper.sourceCues(from: Self.transcript, fileName: "talk.mp4"))
    }

    /// An SRT as an older planner wrote it, with its record.
    private func writeStaleSubtitle(named name: String = "talk.local-asr.en.srt") throws -> URL {
        let subtitle = directory.appendingPathComponent(name)
        try Self.olderPlannerOutput.write(to: subtitle, atomically: true, encoding: .utf8)
        try XCTUnwrap(planStore.recordPlannedSubtitle(
            subtitle,
            transcriptCacheKey: cacheKey,
            videoFileName: "talk.mp4",
            audioActivity: nil,
            plannerVersion: LocalASRCuePlanner.version - 1
        ))
        return subtitle
    }

    func testStaleUneditedSubtitleIsReplannedFromTheTranscriptCache() throws {
        let subtitle = try writeStaleSubtitle()
        XCTAssertNotEqual(currentPlannerOutput, Self.olderPlannerOutput)

        XCTAssertEqual(planStore.refreshIfStale(subtitle), .refreshed)
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), currentPlannerOutput)
        XCTAssertEqual(planStore.refreshIfStale(subtitle), .upToDate)
    }

    func testEditedSubtitleIsNeverRewritten() throws {
        let subtitle = try writeStaleSubtitle()
        let edited = Self.olderPlannerOutput.replacingOccurrences(of: "first", with: "edited")
        try edited.write(to: subtitle, atomically: true, encoding: .utf8)

        XCTAssertEqual(planStore.refreshIfStale(subtitle), .notTracked)
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), edited)
    }

    func testSubtitleCorrectedInMoongateIsNeverRewrittenEvenOnceItReadsAsPlannedAgain() throws {
        // Every correction was put back, so the bytes match the record again; the subtitle
        // document beside it still keys its history by cue position.
        let subtitle = try writeStaleSubtitle()
        let document = SubtitleDocument.sidecarURL(forTranslatedSubtitle: subtitle)
        try Data("{}".utf8).write(to: document)

        XCTAssertEqual(planStore.refreshIfStale(subtitle), .notTracked)
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), Self.olderPlannerOutput)

        try FileManager.default.removeItem(at: document)
        XCTAssertEqual(planStore.refreshIfStale(subtitle), .refreshed, "the same file without a document is re-planned")
    }

    func testSubtitleWithoutRecordIsLeftAlone() throws {
        let subtitle = directory.appendingPathComponent("legacy.local-asr.en.srt")
        try Self.olderPlannerOutput.write(to: subtitle, atomically: true, encoding: .utf8)

        XCTAssertEqual(planStore.refreshIfStale(subtitle), .notTracked)
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), Self.olderPlannerOutput)
    }

    func testChangedOrMissingTranscriptLeavesSubtitleAlone() throws {
        let subtitle = try writeStaleSubtitle()
        let replaced = ASRTranscript(
            id: "plan-store-test",
            languageCode: "en",
            words: [ASRWord(text: "Different.", startSeconds: 0, endSeconds: 1)],
            sourceModelID: "whisper.cpp:test"
        )
        try cacheStore.write(transcript: replaced, cacheKey: cacheKey, audioFingerprint: "sha256:other")

        XCTAssertEqual(planStore.refreshIfStale(subtitle), .transcriptUnavailable)
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), Self.olderPlannerOutput)

        try FileManager.default.removeItem(at: cacheStore.transcriptURL(cacheKey: cacheKey))
        XCTAssertEqual(planStore.refreshIfStale(subtitle), .transcriptUnavailable)
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), Self.olderPlannerOutput)
    }

    func testCopyForALibraryReprocessIsFoundByItsBytes() throws {
        let original = try writeStaleSubtitle()
        let versionDirectory = directory.appendingPathComponent("v2", isDirectory: true)
        try FileManager.default.createDirectory(at: versionDirectory, withIntermediateDirectories: true)
        let copy = versionDirectory.appendingPathComponent(original.lastPathComponent)
        try FileManager.default.copyItem(at: original, to: copy)

        XCTAssertEqual(planStore.refreshIfStale(copy), .refreshed)
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), currentPlannerOutput)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), Self.olderPlannerOutput)
    }

    func testNothingIsRecordedWhenTheTranscriptIsNotCached() throws {
        let subtitle = directory.appendingPathComponent("uncached.local-asr.en.srt")
        try Self.olderPlannerOutput.write(to: subtitle, atomically: true, encoding: .utf8)

        XCTAssertNil(try planStore.recordPlannedSubtitle(
            subtitle,
            transcriptCacheKey: "local-asr:not-cached",
            videoFileName: "talk.mp4",
            audioActivity: nil
        ))
        XCTAssertEqual(planStore.refreshIfStale(subtitle), .notTracked)
    }

    func testGeneratorsWithoutAPlanStoreNeverTouchSubtitles() throws {
        let subtitle = try writeStaleSubtitle()
        let generator = WhisperCppLocalASRSubtitleGenerator(
            ffmpegURL: directory.appendingPathComponent("ffmpeg"),
            workDirectoryURL: directory.appendingPathComponent("work", isDirectory: true),
            recognizer: WhisperCppSpeechRecognizer(
                runtime: ASRRuntimeInfo(executableURL: directory.appendingPathComponent("whisper-cli")),
                modelURL: directory.appendingPathComponent("ggml-test.bin"),
                outputDirectoryURL: directory.appendingPathComponent("out", isDirectory: true)
            ),
            modelID: "whisper.cpp:test"
        )

        XCTAssertEqual(generator.refreshStaleSourceSubtitle(subtitle), .notTracked)
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), Self.olderPlannerOutput)
    }
}
