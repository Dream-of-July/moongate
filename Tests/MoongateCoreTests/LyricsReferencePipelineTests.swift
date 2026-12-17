#if canImport(Darwin)
import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// The lyrics reference inside a task: when it is asked, what the translator gets,
/// and what the task remembers. A reprocess that reuses a video and a recognized
/// song subtitle already on disk; LRCLIB and the translation service are fakes.
@MainActor
final class LyricsReferencePipelineTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyrics-pipeline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testARecognizedSongIsCheckedBeforeItIsTranslated() async throws {
        let translator = LyricsAwareFakeTranslator()
        let search = SearchLog()
        let queue = makeQueue(translator: translator, search: search) { _ in .records([Self.song], fromCache: false) }
        let id = try enqueue(in: queue, name: "Sky Band Song")

        XCTAssertTrue(queue.start(id: id))
        let item = try await waitFor(id, in: queue) { $0.stage == .done }

        XCTAssertEqual(search.requests.count, 1)
        XCTAssertEqual(translator.references.count, 1)
        XCTAssertEqual(translator.references.first??.sourceValue, "lrclib:41")
        XCTAssertEqual(translator.references.first??.tier, .strong)
        XCTAssertEqual(item.lyricsReferenceSource, "lrclib:41")
        XCTAssertEqual(item.lyricsChangedCueCount, 2)
        XCTAssertFalse(item.partialFailure)
    }

    func testNothingIsAskedWhenTheSettingIsOffItIsNoSongOrTheTaskDeclines() async throws {
        let translator = LyricsAwareFakeTranslator()
        let search = SearchLog()
        let queue = makeQueue(translator: translator, search: search) { _ in .records([Self.song], fromCache: false) }

        var off = AppSettings(localASREnabled: true)
        off.lyricsReferenceEnabled = false
        let switchedOff = try enqueue(in: queue, name: "Sky Band Song", settings: off)
        let talk = try enqueue(in: queue, name: "Morning talk", texts: ["今日はいい天気ですね", "では始めましょう", "また明日"])
        let declined = try enqueue(in: queue, name: "Sky Band Song again", declines: true)

        for id in [switchedOff, talk, declined] {
            XCTAssertTrue(queue.start(id: id))
            let item = try await waitFor(id, in: queue) { $0.stage == .done }
            XCTAssertNil(item.lyricsReferenceSource)
        }
        XCTAssertTrue(search.requests.isEmpty)
        XCTAssertEqual(translator.references.count, 3)
        XCTAssertTrue(translator.references.allSatisfy { $0 == nil })

        let declinedItem = try XCTUnwrap(queue.items.first { $0.id == declined })
        XCTAssertTrue(declinedItem.declinesLyricsReference)
        XCTAssertFalse(declinedItem.settings.lyricsReferenceEnabled)
        let record = try XCTUnwrap(JobRecord(item: Self.runningCopy(of: declinedItem)))
        XCTAssertEqual(record.declinesLyricsReference, true)
        XCTAssertNil(try XCTUnwrap(JobRecord(item: Self.runningCopy(of: queue.items.first { $0.id == talk }!))).declinesLyricsReference)
    }

    func testTurningTheSettingOffReachesATaskAlreadyOnItsWay() async throws {
        // The task took the setting (on) when it was added; the person turned it off since.
        let translator = LyricsAwareFakeTranslator()
        let search = SearchLog()
        let queue = makeQueue(translator: translator, search: search) { _ in .records([Self.song], fromCache: false) }
        var liveSetting = true
        queue.runner.lyricsReferenceAllowed = { liveSetting }
        let id = try enqueue(in: queue, name: "Sky Band Song")
        XCTAssertTrue(try XCTUnwrap(queue.items.first { $0.id == id }).settings.lyricsReferenceEnabled)
        liveSetting = false

        XCTAssertTrue(queue.start(id: id))
        let item = try await waitFor(id, in: queue) { $0.stage == .done }

        XCTAssertTrue(search.requests.isEmpty)
        XCTAssertNil(item.lyricsReferenceSource)
        XCTAssertEqual(translator.references.count, 1)
        XCTAssertNil(translator.references.first ?? nil)
    }

    func testAnImportedFileNameIsNeverSentAsASongTitle() async throws {
        let translator = LyricsAwareFakeTranslator()
        let search = SearchLog()
        let queue = makeQueue(translator: translator, search: search) { _ in .records([Self.song], fromCache: false) }
        let id = try enqueue(in: queue, name: "Sky Band Song", sourceURL: "moongate-library://\(UUID().uuidString)")

        XCTAssertTrue(queue.start(id: id))
        let item = try await waitFor(id, in: queue) { $0.stage == .done }

        XCTAssertTrue(search.requests.isEmpty)
        XCTAssertNil(item.lyricsReferenceSource)
        XCTAssertNotNil(item.translatedSubtitle)
    }

    func testAnAutomaticSourceLanguageIsReadAsTheDetectedOne() async throws {
        let translator = LyricsAwareFakeTranslator()
        let search = SearchLog()
        let queue = makeQueue(translator: translator, search: search) { _ in .records([Self.song], fromCache: false) }
        let id = try enqueue(in: queue, name: "Sky Band Song", trackLanguage: "auto")

        XCTAssertTrue(queue.start(id: id))
        _ = try await waitFor(id, in: queue) { $0.stage == .done }

        XCTAssertEqual(translator.references.first??.languageCode, "ja")
        XCTAssertEqual(translator.sources, ["ja"])
    }

    func testAFailedLookupStillTranslates() async throws {
        let translator = LyricsAwareFakeTranslator()
        let search = SearchLog()
        let queue = makeQueue(translator: translator, search: search) { _ in .failed(.network) }
        let id = try enqueue(in: queue, name: "Sky Band Song")

        XCTAssertTrue(queue.start(id: id))
        let item = try await waitFor(id, in: queue) { $0.stage == .done }

        XCTAssertFalse(search.requests.isEmpty)
        XCTAssertEqual(translator.references.count, 1)
        XCTAssertNil(translator.references.first ?? nil)
        XCTAssertNil(item.lyricsReferenceSource)
        XCTAssertFalse(item.partialFailure)
        XCTAssertNotNil(item.translatedSubtitle)
    }

    func testAFinishedTranslationUsedAsItIsKeepsItsLyricsRecord() async throws {
        // A reprocess that only changes the style hands the pipeline the finished
        // translation; nothing is translated or looked up, but the new version must
        // still say which lyrics that translation was checked against.
        let translator = LyricsAwareFakeTranslator()
        let search = SearchLog()
        let queue = makeQueue(translator: translator, search: search) { _ in .records([Self.song], fromCache: false) }
        let name = "Sky Band Song restyled"
        let video = directory.appendingPathComponent("\(name).mp4")
        try Data().write(to: video)
        let recognized = directory.appendingPathComponent("\(name).local-asr.ja.srt")
        try serializeSRT(SyntheticLyrics.cues(LyricsReferenceStageTests.recognizedSky))
            .write(to: recognized, atomically: true, encoding: .utf8)
        let translated = try await translator.translate(
            srtFile: recognized, style: .bilingual, context: TranslationContext(),
            lyricsReference: Self.acceptedSong, control: nil, progress: { _ in }
        )
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: translated)
        // As `ViewModel` hands over a completed subtitle that is reused as it is.
        let track = ReprocessWorkspace.subtitleTrack(kind: .importedFile, file: translated, finishedTranslationLanguage: "zh-Hans")
        let request = DownloadRequest(
            url: "https://example.com/\(UUID().uuidString)",
            videoID: "lyrics-\(UUID().uuidString)",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "zh-Hans",
            subtitleSourcePolicy: .importedFile,
            destinationDirectory: directory
        )
        var settings = AppSettings(localASREnabled: true)
        settings.translationTargetLanguage = "zh-Hans"
        let id = queue.runner.enqueueReprocess(
            info: VideoInfo(
                sourceURL: request.url, videoID: request.videoID, title: name, durationText: nil,
                thumbnailURL: nil, uploader: "Sky Band Official", formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
            ),
            request: request,
            chineseMode: .srtOnly,
            settings: settings,
            existingFiles: [video, recognized, translated, sidecar],
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            startImmediately: false
        )

        XCTAssertTrue(queue.start(id: id))
        let item = try await waitFor(id, in: queue) { $0.stage == .done }

        XCTAssertTrue(search.requests.isEmpty)
        XCTAssertEqual(translator.references.count, 1, "only the fixture's own translation")
        XCTAssertEqual(item.lyricsReferenceSource, "lrclib:41")
        XCTAssertEqual(item.lyricsChangedCueCount, 2)
    }

    // MARK: - Fixtures

    nonisolated static let acceptedSong = AcceptedLyricsReference(
        candidate: song, lines: SyntheticLyrics.skyLines, languageCode: "ja", tier: .strong,
        coverage: 0.9, matchedCueCount: 6, versionMismatch: false, mediaDurationSeconds: nil, algorithmVersion: 101
    )

    nonisolated static let song = SyntheticLyrics.candidate(id: 41, track: "Sky Band Song", artist: "Sky Band", lines: SyntheticLyrics.skyLines)

    /// A recorded copy of a finished item, as if it were still translating.
    static func runningCopy(of item: QueueManager.QueueItem) -> QueueManager.QueueItem {
        var copy = item
        copy.stage = .translating
        return copy
    }

    private func makeQueue(
        translator: LyricsAwareFakeTranslator,
        search: SearchLog,
        answer: @escaping @Sendable (LyricsQuery.Request) -> LRCLIBSearchOutcome
    ) -> QueueManager {
        let queue = QueueManager(
            engine: LyricsNoDownloadEngine(),
            makeTranslator: { _ in translator },
            makeBurner: { LyricsUnusedBurner() },
            needsHEVCRelabel: { _ in false }
        )
        queue.runner.lyricsReferenceStage = LyricsReferenceStage(
            search: { request, _, _ in
                search.record(request)
                return answer(request)
            },
            normalizer: TokenizerLyricsReadingNormalizer()
        )
        return queue
    }

    private func enqueue(
        in queue: QueueManager,
        name: String,
        texts: [String] = LyricsReferenceStageTests.recognizedSky,
        settings: AppSettings = AppSettings(localASREnabled: true),
        declines: Bool = false,
        sourceURL: String? = nil,
        trackLanguage: String = "ja"
    ) throws -> UUID {
        let video = directory.appendingPathComponent("\(name).mp4")
        try Data().write(to: video)
        let subtitle = directory.appendingPathComponent("\(name).local-asr.ja.srt")
        try serializeSRT(SyntheticLyrics.cues(texts)).write(to: subtitle, atomically: true, encoding: .utf8)
        let track = SubtitleChoice(languageCode: trackLanguage, label: "Japanese · Local recognition", sourceKind: .localASR)
        let request = DownloadRequest(
            url: sourceURL ?? "https://example.com/\(UUID().uuidString)",
            videoID: "lyrics-\(UUID().uuidString)",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "ja",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: directory
        )
        var settings = settings
        settings.translationTargetLanguage = "zh-Hans"
        return queue.runner.enqueueReprocess(
            info: VideoInfo(
                sourceURL: request.url, videoID: request.videoID, title: name, durationText: nil,
                thumbnailURL: nil, uploader: "Sky Band Official", formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
            ),
            request: request,
            chineseMode: .srtOnly,
            settings: settings,
            existingFiles: [video, subtitle],
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            declinesLyricsReference: declines,
            startImmediately: false
        )
    }

    @discardableResult
    private func waitFor(
        _ id: UUID,
        in queue: QueueManager,
        timeout: TimeInterval = 10,
        _ condition: (QueueManager.QueueItem) -> Bool
    ) async throws -> QueueManager.QueueItem {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = queue.items.first(where: { $0.id == id }), condition(item) { return item }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let item = queue.items.first { $0.id == id }
        XCTFail("Timed out; stage \(String(describing: item?.stage)), status \(String(describing: item?.statusText))")
        throw CancellationError()
    }
}

/// Takes reference lyrics like the real translator, and writes a subtitle document
/// that records them (two cues corrected) when it gets one.
final class LyricsAwareFakeTranslator: LyricsReferenceAwareTranslator, @unchecked Sendable {
    private let lock = NSLock()
    private var received: [AcceptedLyricsReference?] = []
    private var receivedSources: [String?] = []
    var sources: [String?] { lock.withLock { receivedSources } }

    var references: [AcceptedLyricsReference?] { lock.withLock { received } }

    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await translate(srtFile: srtFile, style: style, context: TranslationContext(), lyricsReference: nil, control: control, progress: progress)
    }

    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        context: TranslationContext,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await translate(srtFile: srtFile, style: style, context: context, lyricsReference: nil, control: control, progress: progress)
    }

    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        context: TranslationContext,
        lyricsReference: AcceptedLyricsReference?,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        lock.withLock {
            received.append(lyricsReference)
            receivedSources.append(context.sourceLanguage)
        }
        let output = srtFile.deletingPathExtension().appendingPathExtension("zh-Hans.srt")
        try "1\n00:00:01,000 --> 00:00:04,000\n你好\n".write(to: output, atomically: true, encoding: .utf8)
        if let lyricsReference {
            let document = SubtitleDocument(
                targetLanguage: "zh-Hans", style: .bilingual,
                cues: [SubtitleDocument.Cue(start: 1, end: 4, original: "星空", translation: "你好", recognized: "ほしぞら")],
                lyricsReference: SubtitleDocument.LyricsReference(
                    provider: lyricsReference.provider, id: lyricsReference.candidate.id,
                    trackName: lyricsReference.candidate.trackName, artistName: lyricsReference.candidate.artistName,
                    lyricsDurationSeconds: nil, mediaDurationSeconds: nil, versionMismatch: false,
                    coveredCueRatio: lyricsReference.coverage, matchedCueCount: 6, changedCueCount: 2, algorithmVersion: 101
                )
            )
            try document.encodedData().write(to: SubtitleDocument.sidecarURL(forTranslatedSubtitle: output))
        }
        progress(1)
        return output
    }
}

private struct LyricsNoDownloadEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo {
        throw MoongateError.analyzeFailed("not used")
    }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        XCTFail("A reprocess that reuses its files must not download")
        throw MoongateError.downloadFailed("not used")
    }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}

private struct LyricsUnusedBurner: SubtitleBurner {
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
        XCTFail("Subtitle files only: nothing is burned")
        throw MoongateError.burnFailed("not used")
    }
}
#endif
