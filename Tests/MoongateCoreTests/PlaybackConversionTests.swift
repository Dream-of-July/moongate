import Foundation
import XCTest
@testable import MoongateCore

/// 4K prefers H.265 (owner's decision 2026-12-13): a 2K/4K "Automatic" download in a
/// codec this Mac cannot decode becomes H.265 after downloading.
final class PlaybackConversionTests: XCTestCase {
    private let automatic = "best[hevc,h264]"
    private let noHardware: (String) -> Bool = { _ in false }

    // MARK: Decision

    func testConvertsOnlyUndecodable2KAnd4KAutomaticDownloads() {
        func converts(_ codec: String?, _ width: Int?, _ height: Int?,
                      format: OutputFormat = .original, formatID: String? = nil,
                      decodes: @escaping (String) -> Bool = { _ in false }) -> Bool {
            PlaybackConversion.needsConversion(
                outputFormat: format, formatID: formatID ?? automatic,
                codec: codec, width: width, height: height, hardwareDecodes: decodes
            )
        }
        XCTAssertTrue(converts("av1", 3840, 2160))
        XCTAssertTrue(converts("av01.0.12M.10", 3840, 2160))
        XCTAssertTrue(converts("vp9", 3840, 2160))
        XCTAssertTrue(converts("vp09.00.51.08", 2560, 1440))
        XCTAssertTrue(converts("av1", 2160, 3840), "portrait 4K")
        XCTAssertTrue(converts("av1", 1440, 1440))
        XCTAssertTrue(converts("av1", 3840, 2160, formatID: "2160p[av1,hevc,h264]"))

        XCTAssertFalse(converts("av1", 1920, 1080), "below 1440 nothing changes")
        XCTAssertFalse(converts("av1", 1080, 1920), "a portrait 1080p video is 1080p")
        XCTAssertFalse(converts("av1", 3840, 1439))
        XCTAssertFalse(converts("hevc", 3840, 2160))
        XCTAssertFalse(converts("h264", 3840, 2160))
        XCTAssertFalse(converts(nil, 3840, 2160))
        XCTAssertFalse(converts("av1", nil, 2160))
        XCTAssertFalse(converts("av1", 3840, 2160, decodes: { $0 == "av1" }), "this Mac decodes AV1")
        XCTAssertTrue(converts("vp9", 3840, 2160, decodes: { $0 == "av1" }))

        // Only "Automatic": "Original", exact formats and explicit conversions are left alone.
        XCTAssertFalse(converts("av1", 3840, 2160, formatID: "best"))
        XCTAssertFalse(converts("av1", 3840, 2160, formatID: YtDlpEngine.videoTierFormatSelector(height: 2160)))
        XCTAssertFalse(converts("av1", 3840, 2160, format: .mp4H265, formatID: "best[hevc]"))
        XCTAssertFalse(converts("av1", 3840, 2160, format: .mp4H264, formatID: "best[h264]"))
        XCTAssertFalse(converts("av1", 3840, 2160, format: .mkv))
    }

    // MARK: Reusing a file already on disk

    func testAnExistingFileIsReusedOnlyWhenNoConversionWouldReplaceIt() {
        let av1Choice = ExistingDownload.Choice(path: "/tmp/v.mp4", codec: "av1", width: 3840, height: 2160)
        func holds(_ choice: ExistingDownload.Choice, _ codec: String?, _ width: Int?, _ height: Int?,
                   formatID: String? = nil) -> Bool {
            ExistingDownload.holdsAutomaticChoice(
                choice, outputFormat: .original, formatID: formatID ?? automatic,
                codec: codec, width: width, height: height, hardwareDecodes: noHardware
            )
        }
        XCTAssertFalse(holds(av1Choice, "av1", 3840, 2160), "converting would replace a file another item may own")
        XCTAssertTrue(holds(av1Choice, "hevc", 3840, 2160), "what the conversion would have produced")
        XCTAssertFalse(holds(av1Choice, "hevc", 1920, 1080))
        let hdChoice = ExistingDownload.Choice(path: "/tmp/v.mp4", codec: "h264", width: 1920, height: 1080)
        XCTAssertTrue(holds(hdChoice, "h264", 1920, 1080), "below 1440 nothing changes")
        XCTAssertFalse(holds(hdChoice, "hevc", 1920, 1080))
        XCTAssertTrue(holds(av1Choice, "av1", 3840, 2160, formatID: "best"), "\"Original\" keeps reusing as before")
    }

    // MARK: Command line

    func testTheCommandLineAsksForTheAppsAutomaticChoice() {
        let tier = YtDlpEngine.videoTierFormatSelector(height: 2160)
        var settings = AppSettings()
        XCTAssertEqual(
            CLIRunPlanner.downloadFormatID(forTopFormat: tier, settings: settings, playableCodecs: [.hevc, .h264]),
            "2160p[hevc,h264]"
        )
        let twoK = YtDlpEngine.videoTierFormatSelector(height: 1440)
        XCTAssertEqual(
            CLIRunPlanner.downloadFormatID(forTopFormat: twoK, settings: settings, playableCodecs: [.hevc, .h264]),
            "1440p[hevc,h264]"
        )
        for height in [1080, 720, 1200] {
            let small = YtDlpEngine.videoTierFormatSelector(height: height)
            XCTAssertEqual(
                CLIRunPlanner.downloadFormatID(forTopFormat: small, settings: settings, playableCodecs: [.hevc, .h264]),
                small,
                "below 1440 the command line keeps downloading the exact tier"
            )
        }
        XCTAssertEqual(CLIRunPlanner.downloadFormatID(forTopFormat: "best", settings: settings), "best",
                       "a direct file names no size")
        XCTAssertEqual(CLIRunPlanner.downloadFormatID(forTopFormat: "audio", settings: settings), "audio")
        settings.downloadPrefersPlayableFormat = false
        XCTAssertEqual(CLIRunPlanner.downloadFormatID(forTopFormat: tier, settings: settings), tier)
        settings.downloadPrefersPlayableFormat = true
        settings.lastOutputFormat = .mp4H265
        XCTAssertEqual(CLIRunPlanner.downloadFormatID(forTopFormat: tier, settings: settings), tier)
    }

    // MARK: Pipeline

    @MainActor
    func testA4KAV1DownloadIsConvertedAndReplacesTheOriginal() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = makeRunner(folder: folder, codec: "av1")
        let converted = Converted()
        runner.playbackConverter = { video, _, _, _, progress in
            progress(0.5)
            let output = video.deletingPathExtension().appendingPathExtension("mp4")
            try Data("hevc".utf8).write(to: output)
            converted.record(video)
            progress(1)
            return output
        }
        let id = enqueue(in: runner, folder: folder)
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        XCTAssertEqual(converted.inputs.map(\.lastPathComponent), ["video.webm"])
        XCTAssertEqual(item.resultFiles.map(\.lastPathComponent), ["video.mp4"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("video.webm").path))
        XCTAssertFalse(item.isConversionPending)
        XCTAssertNil(item.playbackConversionNote)
        XCTAssertNil(item.statusText)
    }

    /// When ffprobe cannot say whether the file is HDR, the request's HDR wish decides,
    /// as for every other conversion, so an HDR 4K file is not flattened to 8-bit SDR.
    @MainActor
    func testTheConversionFallsBackToTheRequestsHDRWish() async throws {
        for preferHDR in [false, true] {
            let folder = try makeFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let runner = makeRunner(folder: folder, codec: "av1")
            let fallbacks = HDRFallbacks()
            runner.playbackConverter = { video, _, sourceIsHDRFallback, _, _ in
                fallbacks.record(sourceIsHDRFallback)
                let output = video.deletingPathExtension().appendingPathExtension("mp4")
                try Data("hevc".utf8).write(to: output)
                return output
            }
            let id = enqueue(in: runner, folder: folder, preferHDR: preferHDR)
            try await waitFor(id, in: runner) { $0.stage == .done }
            XCTAssertEqual(fallbacks.values, [preferHDR])
        }
    }

    @MainActor
    func testAFailedConversionKeepsTheOriginalAndLeavesANote() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = makeRunner(folder: folder, codec: "vp9")
        runner.playbackConverter = { _, _, _, _, _ in throw MoongateError.burnFailed("no encoder") }
        let id = enqueue(in: runner, folder: folder)
        let item = try await waitFor(id, in: runner) { $0.stage == .done }

        let original = folder.appendingPathComponent("video.webm")
        XCTAssertEqual(item.resultFiles, [original])
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "original")
        XCTAssertFalse(item.isConversionPending)
        XCTAssertEqual(item.playbackConversionNote, CoreL10n.t(L.Queue.playbackConversionKeptOriginal))
        XCTAssertEqual(item.statusText, CoreL10n.t(L.Queue.playbackConversionKeptOriginal))
    }

    /// A retry that keeps the downloaded video (here: a subtitle task) does not convert
    /// again, so the original it kept is still the file and the note stays.
    @MainActor
    func testARetryThatKeepsTheVideoKeepsTheNote() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = makeRunner(folder: folder, codec: "vp9")
        let attempts = Converted()
        runner.playbackConverter = { video, _, _, _, _ in
            attempts.record(video)
            throw MoongateError.burnFailed("no encoder")
        }
        let id = enqueue(in: runner, folder: folder, chineseMode: .burnIn)
        let first = try await waitFor(id, in: runner, allowFailure: true) { ($0.stage == .done || $0.stage.isFailed) }
        let note = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
        XCTAssertEqual(first.playbackConversionNote, note)
        XCTAssertEqual(first.resultFiles, [folder.appendingPathComponent("video.webm")])

        runner.retry(id)
        XCTAssertEqual(runner.items.first { $0.id == id }?.playbackConversionNote, note)
        let second = try await waitFor(id, in: runner, allowFailure: true) {
            $0.generation > first.generation && ($0.stage == .done || $0.stage.isFailed)
        }
        XCTAssertEqual(attempts.inputs.count, 1, "the kept video is not converted again")
        XCTAssertEqual(second.resultFiles, [folder.appendingPathComponent("video.webm")])
        XCTAssertEqual(second.playbackConversionNote, note)
    }

    /// A retry that downloads again converts again, so the old note goes with the old file.
    @MainActor
    func testARetryThatDownloadsAgainStartsWithoutTheNote() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = makeRunner(folder: folder, codec: "vp9")
        let attempts = Converted()
        runner.playbackConverter = { video, _, _, _, _ in
            attempts.record(video)
            if attempts.inputs.count == 1 { throw MoongateError.burnFailed("no encoder") }
            let output = video.deletingPathExtension().appendingPathExtension("mp4")
            try Data("hevc".utf8).write(to: output)
            return output
        }
        let id = enqueue(in: runner, folder: folder)
        let first = try await waitFor(id, in: runner) { $0.stage == .done }
        XCTAssertNotNil(first.playbackConversionNote)

        runner.retry(id)
        XCTAssertNil(runner.items.first { $0.id == id }?.playbackConversionNote)
        let second = try await waitFor(id, in: runner) { $0.generation > first.generation && $0.stage == .done }
        XCTAssertEqual(attempts.inputs.count, 2)
        XCTAssertNil(second.playbackConversionNote)
        XCTAssertEqual(second.resultFiles.map(\.lastPathComponent), ["video.mp4"])
    }

    /// A reprocess that reuses the previous version's video carries its note into the
    /// new version; one that downloads a fresh video does not.
    @MainActor
    func testAReprocessReusingTheVideoCarriesTheNote() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("video.webm")
        try Data("original".utf8).write(to: video)
        let runner = makeRunner(folder: folder, codec: "vp9")
        runner.playbackConverter = { _, _, _, _, _ in
            XCTFail("a reused video is not converted again")
            throw MoongateError.cancelled
        }
        let (request, info) = requestAndInfo(folder: folder)
        let note = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)

        let reused = runner.enqueueReprocess(
            info: info, request: request, chineseMode: .off, settings: AppSettings(),
            existingFiles: [video], libraryItemID: UUID(), libraryVersionID: UUID(),
            reuseExistingArtifacts: true, playbackConversionKeptOriginal: true
        )
        let item = try await waitFor(reused, in: runner) { $0.stage == .done }
        XCTAssertEqual(item.playbackConversionNote, note)
        XCTAssertEqual(item.statusText, note)

        let refreshed = runner.enqueueReprocess(
            info: info, request: request, chineseMode: .off, settings: AppSettings(),
            existingFiles: [], libraryItemID: UUID(), libraryVersionID: UUID(),
            reuseExistingArtifacts: false, playbackConversionKeptOriginal: true,
            startImmediately: false
        )
        XCTAssertNil(runner.items.first { $0.id == refreshed }?.playbackConversionNote)
    }

    @MainActor
    func testNothingIsConvertedBelow2KOrForAPlayableCodec() async throws {
        for (codec, width, height) in [("av1", 1920, 1080), ("hevc", 3840, 2160)] {
            let folder = try makeFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let runner = makeRunner(folder: folder, codec: codec, width: width, height: height)
            runner.playbackConverter = { _, _, _, _, _ in
                XCTFail("\(codec) \(width)x\(height) must not be converted")
                throw MoongateError.cancelled
            }
            let id = enqueue(in: runner, folder: folder)
            let item = try await waitFor(id, in: runner) { $0.stage == .done }
            XCTAssertEqual(item.resultFiles.map(\.lastPathComponent), ["video.webm"])
            XCTAssertNil(item.playbackConversionNote)
        }
    }

    /// The real conversion path on a tiny 2K AV1 file: it comes out as H.265 under the
    /// same name, replacing the original only once the new file is complete.
    @MainActor
    func testTheRealConversionTurnsA2KAV1FileIntoH265InPlace() async throws {
        guard let ffmpeg = FFmpegBurner.locateAnyFFmpeg() else { throw XCTSkip("needs ffmpeg") }
        try XCTSkipUnless(FFmpegBurner.encoderAvailable("libsvtav1", ffmpeg: ffmpeg), "needs an AV1 encoder for the sample")
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sample = folder.appendingPathComponent("sample.mp4")
        let (status, tail) = try await YtDlpEngine.runStreaming(
            ProcessSpec(executable: URL(fileURLWithPath: ffmpeg), arguments: [
                "-nostdin", "-y", "-f", "lavfi", "-i", "testsrc2=size=1440x1440:rate=10", "-t", "0.5",
                "-c:v", "libsvtav1", "-preset", "12", "-pix_fmt", "yuv420p", sample.path,
            ], environment: YtDlpEngine.subprocessEnvironment()),
            program: "ffmpeg",
            options: ProcessRunOptions(stopPolicy: .interruptThenKill(grace: 3, scope: .directChildren))
        ) { _ in }
        XCTAssertEqual(status, 0, tail)
        let before = await FFmpegBurner.probeVideoShape(file: sample)
        XCTAssertEqual(FFmpegBurner.normalizedVideoCodec(before.codec), "av1")

        let runner = PipelineRunner(
            engine: CopyingEngine(sample: sample, file: folder.appendingPathComponent("video.mp4")),
            needsHEVCRelabel: { _ in false },
            concurrencySettings: AppSettings()
        )
        runner.availableCapacity = { _ in nil }
        runner.playbackHardwareDecodes = noHardware
        let id = enqueue(in: runner, folder: folder, settings: AppSettings(encodeBackend: .software))
        let item = try await waitFor(id, in: runner, timeout: 120) { $0.stage == .done }

        XCTAssertNil(item.playbackConversionNote)
        XCTAssertEqual(item.resultFiles.map(\.lastPathComponent), ["video.mp4"])
        let after = await FFmpegBurner.probeVideoShape(file: folder.appendingPathComponent("video.mp4"))
        XCTAssertEqual(FFmpegBurner.normalizedVideoCodec(after.codec), "hevc")
        XCTAssertEqual(after.width, 1440)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("transcoding") }
        XCTAssertEqual(leftovers, [])
    }

    // MARK: Helpers

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-playback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @MainActor
    private func makeRunner(folder: URL, codec: String, width: Int = 3840, height: Int = 2160) -> PipelineRunner {
        let runner = PipelineRunner(
            engine: WritingEngine(file: folder.appendingPathComponent("video.webm")),
            needsHEVCRelabel: { _ in false },
            concurrencySettings: AppSettings()
        )
        runner.availableCapacity = { _ in nil }
        runner.playbackHardwareDecodes = noHardware
        runner.playbackShape = { _ in (codec, width, height) }
        return runner
    }

    @MainActor
    private func enqueue(
        in runner: PipelineRunner,
        folder: URL,
        preferHDR: Bool = false,
        chineseMode: ChineseSubtitleMode = .off,
        settings: AppSettings = AppSettings()
    ) -> UUID {
        let (request, info) = requestAndInfo(folder: folder, preferHDR: preferHDR)
        return runner.enqueue(info: info, request: request, chineseMode: chineseMode, settings: settings)
    }

    private func requestAndInfo(folder: URL, preferHDR: Bool = false) -> (DownloadRequest, VideoInfo) {
        let request = DownloadRequest(
            url: "https://example.test/watch?v=abc",
            videoID: "abc",
            formatID: automatic,
            subtitleLangs: [],
            autoSubtitleLangs: [],
            destinationDirectory: folder,
            preferHDR: preferHDR,
            outputFormat: .original
        )
        let info = VideoInfo(
            sourceURL: request.url, videoID: "abc", title: "video", durationText: nil,
            thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: automatic, label: "Best")], subtitles: []
        )
        return (request, info)
    }

    @MainActor
    @discardableResult
    private func waitFor(
        _ id: UUID,
        in runner: PipelineRunner,
        timeout: TimeInterval = 10,
        allowFailure: Bool = false,
        _ condition: (PipelineRunner.PipelineItem) -> Bool
    ) async throws -> PipelineRunner.PipelineItem {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = runner.items.first(where: { $0.id == id }), condition(item) { return item }
            if !allowFailure, let item = runner.items.first(where: { $0.id == id }), item.stage.isFailed {
                XCTFail("failed: \(String(describing: item.statusText))")
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out: \(String(describing: runner.items.first { $0.id == id }?.stage))")
        throw CancellationError()
    }
}

private final class HDRFallbacks: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var values: [Bool] { lock.withLock { recorded } }
    func record(_ value: Bool) { lock.withLock { recorded.append(value) } }
}

private final class Converted: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URL] = []
    var inputs: [URL] { lock.withLock { values } }
    func record(_ url: URL) { lock.withLock { values.append(url) } }
}

/// "Downloads" by copying a local sample; never touches the network.
private struct CopyingEngine: DownloadEngine {
    let sample: URL
    let file: URL
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        try FileManager.default.copyItem(at: sample, to: file)
        return DownloadResult(files: [file])
    }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}

/// Writes one "downloaded" file; never touches the network.
private struct WritingEngine: DownloadEngine {
    let file: URL
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        try Data("original".utf8).write(to: file)
        return DownloadResult(files: [file])
    }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}
