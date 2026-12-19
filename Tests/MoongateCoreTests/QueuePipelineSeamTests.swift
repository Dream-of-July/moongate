import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// Behaviour of the translate and burn stages through the injected translator and burner
/// (M4b S2). Every run reuses a video and a local-recognition subtitle already on disk, so
/// nothing is downloaded, recognised, translated or encoded for real.
@MainActor
final class QueuePipelineSeamTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-seams-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testTranslationFailureSettlesAsPartialSuccessKeepingTheVideo() async throws {
        let translator = FakeTranslator(fails: true)
        let burner = FakeBurner()
        let queue = makeQueue(translator: translator, burner: burner)
        let (id, video) = try enqueue(in: queue, mode: .burnIn)

        XCTAssertTrue(queue.start(id: id))
        let item = try await waitFor(id, in: queue) { $0.stage == .done }

        XCTAssertTrue(item.partialFailure, "A failed translation keeps the download as a partial success")
        XCTAssertTrue(item.resultFiles.contains(video))
        XCTAssertEqual(translator.callCount, 1)
        XCTAssertEqual(burner.callCount, 0, "Nothing to burn without a translation")
    }

    func testEachRunTranslatesOnceAndBurnsTheTranslation() async throws {
        let translator = FakeTranslator(fails: false)
        let burner = FakeBurner()
        let queue = makeQueue(translator: translator, burner: burner)
        let (id, video) = try enqueue(in: queue, mode: .burnIn)

        XCTAssertTrue(queue.start(id: id))
        let item = try await waitFor(id, in: queue) { $0.stage == .done }

        XCTAssertFalse(item.partialFailure)
        XCTAssertEqual(translator.callCount, 1)
        XCTAssertEqual(burner.callCount, 1)
        XCTAssertEqual(burner.subtitles.first?.lastPathComponent, translator.outputs.first?.lastPathComponent,
                       "The burn uses the translated subtitle")
        XCTAssertEqual(burner.videos.first, video)
        XCTAssertEqual(item.resultFiles.first?.lastPathComponent, burner.outputs.first?.lastPathComponent,
                       "The burned video comes first")
        XCTAssertTrue(item.resultFiles.contains { $0.lastPathComponent == translator.outputs.first?.lastPathComponent })

        // A second run of the same item translates once more, not twice.
        queue.retry(id)
        _ = try await waitFor(id, in: queue) { $0.stage == .done && $0.task == nil }
        XCTAssertEqual(translator.callCount, 2)
    }

    func testCancellingABurnReleasesItsSlotForTheNextTask() async throws {
        let translator = FakeTranslator(fails: false)
        let burner = FakeBurner(suspendFirstCallUntilCancelled: true)
        let queue = makeQueue(translator: translator, burner: burner)
        var oneBurn = AppSettings()
        oneBurn.maxConcurrentBurns = 1
        oneBurn.encodeBackend = .software
        queue.syncConcurrency(from: oneBurn)

        let (first, _) = try enqueue(in: queue, mode: .burnIn, name: "first")
        let (second, _) = try enqueue(in: queue, mode: .burnIn, name: "second")

        XCTAssertTrue(queue.start(id: first))
        _ = try await waitFor(first, in: queue) { $0.stage == .burning }
        try await waitUntil { burner.callCount == 1 }

        XCTAssertTrue(queue.start(id: second))
        // The only burn slot is taken: the second task waits after its translation.
        try await waitUntil { translator.callCount == 2 }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(burner.callCount, 1, "The second burn must wait for the slot")
        XCTAssertNotEqual(queue.items.first { $0.id == second }?.stage, .done)

        queue.cancel(first)
        _ = try await waitFor(first, in: queue) { $0.stage == .cancelled }
        let finished = try await waitFor(second, in: queue) { $0.stage == .done }

        XCTAssertEqual(burner.callCount, 2, "The cancelled burn gave its slot back")
        XCTAssertFalse(finished.partialFailure)
    }

    func testLateBurnCompletionAfterStopDoesNotPublishAndReleasesItsSlot() async throws {
        let translator = FakeTranslator(fails: false)
        let burner = FakeBurner(lateCompletion: .stockPublication)
        defer { burner.releasePublication() }
        let queue = makeQueue(translator: translator, burner: burner)
        var oneBurn = AppSettings()
        oneBurn.maxConcurrentBurns = 1
        oneBurn.encodeBackend = .software
        queue.syncConcurrency(from: oneBurn)

        let (first, video) = try enqueue(in: queue, mode: .burnIn, name: "first")
        let (second, _) = try enqueue(in: queue, mode: .burnIn, name: "second")
        let original = Data("original video bytes".utf8)
        let earlierBurn = Data("previous burn bytes".utf8)
        let occupied = directory.appendingPathComponent("first.fixture-burn.mp4")
        let candidate = directory.appendingPathComponent("first.fixture-burn 2.mp4")
        try original.write(to: video)
        try earlierBurn.write(to: occupied)

        XCTAssertTrue(queue.start(id: first))
        try await waitUntil { burner.waitingForPublication }
        XCTAssertTrue(queue.start(id: second))
        try await waitUntil { translator.callCount == 2 }
        XCTAssertEqual(burner.callCount, 1, "The first finalization still owns the only burn slot")

        queue.cancel(first)
        XCTAssertEqual(queue.items.first { $0.id == first }?.stage, .cancelling)
        burner.releasePublication()
        let cancelled = try await waitFor(first, in: queue) { $0.stage == .cancelled }
        let next = try await waitFor(second, in: queue) { $0.stage == .done }

        XCTAssertFalse(cancelled.partialFailure, "Do not misreport Stop as a failed subtitle burn")
        XCTAssertNil(cancelled.failure)
        XCTAssertTrue(cancelled.resultFiles.contains(video))
        XCTAssertFalse(cancelled.resultFiles.contains(candidate))
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path), "Cancelled private bytes never became a sibling")
        XCTAssertEqual(try Data(contentsOf: video), original)
        XCTAssertEqual(try Data(contentsOf: occupied), earlierBurn)
        let source = directory.appendingPathComponent("first.local-asr.en.srt")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), englishSubtitle())
        XCTAssertEqual(burner.callCount, 2)
        XCTAssertFalse(next.partialFailure)
        let published = try XCTUnwrap(next.resultFiles.first)
        XCTAssertEqual(published.lastPathComponent, "second.fixture-burn.mp4")
        XCTAssertEqual(try Data(contentsOf: published), Data("synthetic encoded video".utf8))
    }

    func testCancelledQueueDoesNotDeleteAnUnownedLateResultURL() async throws {
        let unowned = directory.appendingPathComponent("unrelated.mp4")
        let original = Data("unrelated existing bytes".utf8)
        try original.write(to: unowned)
        let burner = FakeBurner(lateCompletion: .returnUnowned(unowned))
        defer { burner.releasePublication() }
        let queue = makeQueue(translator: FakeTranslator(fails: false), burner: burner)
        let (id, video) = try enqueue(in: queue, mode: .burnIn)

        XCTAssertTrue(queue.start(id: id))
        try await waitUntil { burner.waitingForPublication }
        queue.cancel(id)
        burner.releasePublication()
        let item = try await waitFor(id, in: queue) { $0.stage == .cancelled }

        XCTAssertTrue(item.resultFiles.contains(video))
        XCTAssertFalse(item.resultFiles.contains(unowned))
        XCTAssertEqual(try Data(contentsOf: unowned), original, "A bare result URL is not permission to unlink it")
    }

    /// Retry of a version whose translation finished but whose burn failed (and any
    /// reprocess that only burns again): the track the reprocess path builds makes the
    /// pipeline burn the finished translation as it is. Translating it a second time
    /// would be paid for and would burn a translation of a translation.
    func testReburningAFinishedTranslationNeverTranslatesItAgain() async throws {
        let translator = FakeTranslator(fails: false)
        let burner = FakeBurner()
        let queue = makeQueue(translator: translator, burner: burner)

        let video = directory.appendingPathComponent("Movie.mp4")
        try Data().write(to: video)
        let source = directory.appendingPathComponent("Movie.en.srt")
        try englishSubtitle().write(to: source, atomically: true, encoding: .utf8)
        let translated = directory.appendingPathComponent("Movie.en.zh-Hans.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\nHello\n".write(to: translated, atomically: true, encoding: .utf8)
        XCTAssertTrue(TranslationLanguage.isTranslatedSubtitleFileName(translated.lastPathComponent))

        var settings = AppSettings()
        settings.translationTargetLanguage = "zh-Hans"
        let track = ReprocessWorkspace.subtitleTrack(
            kind: .importedFile,
            file: translated,
            finishedTranslationLanguage: settings.translationTargetLanguage
        )
        let request = DownloadRequest(
            url: "moongate-library://reburn",
            videoID: "seam-reburn",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: track.languageCode,
            sourceLanguageIntent: .automatic,
            subtitleSourcePolicy: .importedFile,
            importedSubtitleFileURL: translated,
            destinationDirectory: directory
        )
        let id = queue.enqueueReprocess(
            info: VideoInfo(
                sourceURL: request.url, videoID: request.videoID, title: "Movie", durationText: nil,
                thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: "best", label: "Best")], subtitles: [track]
            ),
            request: request,
            chineseMode: .burnIn,
            settings: settings,
            existingFiles: [video, source, translated],
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            startImmediately: false
        )

        XCTAssertTrue(queue.start(id: id))
        let item = try await waitFor(id, in: queue) { $0.stage == .done }

        XCTAssertFalse(item.partialFailure)
        XCTAssertEqual(translator.callCount, 0, "The finished translation is not sent to the translation service again")
        XCTAssertEqual(burner.callCount, 1)
        XCTAssertEqual(burner.videos.first, video)
        XCTAssertEqual(burner.subtitles.first?.standardizedFileURL, translated.standardizedFileURL,
                       "The existing translation is what gets burned")
        XCTAssertEqual(item.resultFiles.first?.lastPathComponent, burner.outputs.first?.lastPathComponent)
    }

    /// The record the library keeps for a task that stopped is decided by what was
    /// checked, not by words in its status sentence: a translation error that talks
    /// about configuring something, or about a file, is a plain failure to retry.
    func testAPartlyFinishedTaskIsRecordedByCheckedFactsNotByItsSentence() async throws {
        let reasons = [
            "尚未配置 API 凭证，请在设置里填写。",
            "尚未設定 API 憑證，請在設定裡填寫。",
            "No API credential is configured. Not ready.",
            "找不到文件 glossary.txt (No such file or directory)",
        ]
        for (index, reason) in reasons.enumerated() {
            let queue = makeQueue(translator: FakeTranslator(fails: true, failureReason: reason), burner: FakeBurner())
            // The task recognizes on this Mac, so the old word matching read these as setup.
            let (id, video) = try enqueue(in: queue, mode: .burnIn, name: "facts-\(index)")
            XCTAssertTrue(queue.start(id: id))
            let item = try await waitFor(id, in: queue) { $0.stage == .done }
            XCTAssertTrue(item.partialFailure)
            XCTAssertTrue(item.statusText?.contains(reason) == true, "The sentence still carries the reason")

            let processing = LibraryWorkspaceModel.recordedProcessing(for: item)
            XCTAssertEqual(processing.state, .partialSuccess)
            XCTAssertEqual(processing.attention?.kind, .processingFailed, reason)
            XCTAssertEqual(processing.attention?.resolvedPrimaryAction, .retry, reason)
            XCTAssertNil(processing.attention?.failure, reason)

            // The kept video is gone: that is checked on disk, whatever the sentence says.
            try FileManager.default.removeItem(at: video)
            let moved = LibraryWorkspaceModel.recordedProcessing(for: item)
            XCTAssertEqual(moved.attention?.kind, .fileMissing, reason)
            XCTAssertEqual(moved.attention?.resolvedPrimaryAction, .locateFile, reason)
            XCTAssertEqual(moved.attention?.currentFailure?.kind, .fileMissing, reason)
        }
    }

    /// A retry that keeps the files keeps the recognized subtitle, so it keeps naming the
    /// model that made it.
    func testARetryThatKeepsTheSubtitleKeepsNamingItsModel() async throws {
        let translator = FakeTranslator(fails: false)
        let queue = makeQueue(translator: translator, burner: FakeBurner())
        let (id, _) = try enqueue(in: queue, mode: .srtOnly, name: "inherit", inheritedTranscriptionModel: "whisper.cpp:small-q5_1")

        XCTAssertTrue(queue.start(id: id))
        var item = try await waitFor(id, in: queue) { $0.stage == .done }
        XCTAssertEqual(LibraryWorkspaceModel.recordedProcessing(for: item).configuration.transcriptionModel, "whisper.cpp:small-q5_1")

        queue.retry(id)
        item = try await waitFor(id, in: queue) { $0.stage == .done && $0.task == nil }
        XCTAssertEqual(translator.callCount, 2)
        XCTAssertEqual(item.inheritedTranscriptionModel, "whisper.cpp:small-q5_1")
        XCTAssertEqual(LibraryWorkspaceModel.recordedProcessing(for: item).configuration.transcriptionModel, "whisper.cpp:small-q5_1")
    }

    // MARK: - Fixtures

    private func makeQueue(translator: FakeTranslator, burner: FakeBurner) -> QueueManager {
        QueueManager(
            engine: NoDownloadEngine(),
            makeTranslator: { _ in translator },
            makeBurner: { burner },
            needsHEVCRelabel: { _ in false }
        )
    }

    private func enqueue(
        in queue: QueueManager,
        mode: ChineseSubtitleMode,
        name: String = "video",
        inheritedTranscriptionModel: String? = nil
    ) throws -> (UUID, URL) {
        let video = directory.appendingPathComponent("\(name).mp4")
        try Data().write(to: video)
        let subtitle = directory.appendingPathComponent("\(name).local-asr.en.srt")
        try englishSubtitle().write(to: subtitle, atomically: true, encoding: .utf8)
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        let request = DownloadRequest(
            url: "https://example.com/\(name)",
            videoID: "seam-\(name)",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: directory
        )
        var settings = AppSettings(localASREnabled: true)
        settings.translationTargetLanguage = "zh-Hans"
        let id = queue.enqueueReprocess(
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
            inheritedTranscriptionModel: inheritedTranscriptionModel,
            startImmediately: false
        )
        return (id, video)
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

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for a condition")
        throw CancellationError()
    }
}

private final class FakeTranslator: SubtitleTranslator, @unchecked Sendable {
    private let fails: Bool
    private let failureReason: String
    private let lock = NSLock()
    private var calls = 0
    private var written: [URL] = []

    init(fails: Bool, failureReason: String = "fake translation failure") {
        self.fails = fails
        self.failureReason = failureReason
    }

    var callCount: Int { lock.withLock { calls } }
    var outputs: [URL] { lock.withLock { written } }

    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        lock.withLock { calls += 1 }
        if fails { throw MoongateError.translateFailed(failureReason) }
        let output = srtFile.deletingPathExtension().appendingPathExtension("zh.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: output, atomically: true, encoding: .utf8)
        lock.withLock { written.append(output) }
        progress(1)
        return output
    }
}

private final class FakeBurner: SubtitleBurner, @unchecked Sendable {
    enum LateCompletion: Sendable {
        case stockPublication
        case returnUnowned(URL)
    }

    private let suspendFirstCallUntilCancelled: Bool
    private let lateCompletion: LateCompletion?
    private let lock = NSLock()
    private var publicationReleased = false
    private var publicationWaiter: CheckedContinuation<Void, Never>?
    private var calls = 0
    private var burnedVideos: [URL] = []
    private var burnedSubtitles: [URL] = []
    private var written: [URL] = []

    init(suspendFirstCallUntilCancelled: Bool = false, lateCompletion: LateCompletion? = nil) {
        self.suspendFirstCallUntilCancelled = suspendFirstCallUntilCancelled
        self.lateCompletion = lateCompletion
    }

    var waitingForPublication: Bool { lock.withLock { publicationWaiter != nil } }

    func releasePublication() {
        let waiter = lock.withLock {
            publicationReleased = true
            let waiter = publicationWaiter
            publicationWaiter = nil
            return waiter
        }
        waiter?.resume()
    }

    private func waitForLateCompletion() async {
        // Fake the already successful encoder. It returns when the test
        // lets it, even if Stop marked this task and token meanwhile.
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let alreadyReleased = lock.withLock {
                if publicationReleased { return true }
                publicationWaiter = waiter
                return false
            }
            if alreadyReleased { waiter.resume() }
        }
    }

    var callCount: Int { lock.withLock { calls } }
    var videos: [URL] { lock.withLock { burnedVideos } }
    var subtitles: [URL] { lock.withLock { burnedSubtitles } }
    var outputs: [URL] { lock.withLock { written } }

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
        let call: Int = lock.withLock {
            calls += 1
            burnedVideos.append(video)
            burnedSubtitles.append(subtitle)
            return calls
        }
        if suspendFirstCallUntilCancelled, call == 1 {
            while !(control?.isCancelled ?? true) {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw MoongateError.cancelled
        }
        if let lateCompletion {
            switch lateCompletion {
            case .stockPublication:
                let stage = video.deletingLastPathComponent()
                    .appendingPathComponent("fixture-stage-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: stage) }
                let staged = stage.appendingPathComponent("out.mp4")
                try Data("synthetic encoded video".utf8).write(to: staged)
                progress(1)
                if call == 1 { await waitForLateCompletion() }
                let output = try FFmpegBurner.publishCompletedVideo(staged, beside: video, tag: ".fixture-burn", control: control)
                lock.withLock { written.append(output) }
                return output
            case let .returnUnowned(existing):
                progress(1)
                await waitForLateCompletion()
                return existing
            }
        }
        let output = video.deletingPathExtension().appendingPathExtension("burned.mp4")
        try Data().write(to: output)
        lock.withLock { written.append(output) }
        progress(1)
        return output
    }
}

/// Every test run reuses files already on disk; a download would be a bug.
private struct NoDownloadEngine: DownloadEngine {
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

private func englishSubtitle() -> String {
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
}
