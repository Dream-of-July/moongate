import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// M5: the Mac's Settings show one control where there used to be several. Each surviving
/// control must drive the values the pipeline reads, write every key it replaces so a
/// Windows build reading the same file sees the same choice, and leave hidden keys alone.
@MainActor
final class SettingsMergeTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("settings-merge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Completion reminder

    func testOneCompletionReminderWritesBothNotificationAndSound() throws {
        var settings = AppSettings(completionNotificationsEnabled: true, completionSoundEnabled: false)
        XCTAssertTrue(settings.completionReminderEnabled, "Either one on reads as on")
        settings = AppSettings(completionNotificationsEnabled: false, completionSoundEnabled: true)
        XCTAssertTrue(settings.completionReminderEnabled)
        settings = AppSettings(completionNotificationsEnabled: false, completionSoundEnabled: false)
        XCTAssertFalse(settings.completionReminderEnabled)

        settings.completionReminderEnabled = true
        XCTAssertTrue(settings.completionNotificationsEnabled)
        XCTAssertTrue(settings.completionSoundEnabled)
        settings.completionReminderEnabled = false
        XCTAssertFalse(settings.completionNotificationsEnabled)
        XCTAssertFalse(settings.completionSoundEnabled)

        // Both keys are still written, so the other platform reads the same choice.
        let json = try jsonObject(settings)
        XCTAssertEqual(json["completionNotificationsEnabled"] as? Bool, false)
        XCTAssertEqual(json["completionSoundEnabled"] as? Bool, false)
    }

    // MARK: Cloud recognition

    func testOneCloudSwitchWritesEnableAndConsentAndOffKeepsTheConsent() throws {
        var settings = AppSettings()
        XCTAssertFalse(settings.cloudRecognitionEnabled)

        // Half-on settings from an older build read as off: the pipeline needs both.
        settings = AppSettings(cloudASREnabled: true, cloudASRConsentAccepted: false)
        XCTAssertFalse(settings.cloudRecognitionEnabled)
        settings = AppSettings(cloudASREnabled: false, cloudASRConsentAccepted: true)
        XCTAssertFalse(settings.cloudRecognitionEnabled)

        settings.setCloudRecognitionEnabled(true)
        XCTAssertTrue(settings.cloudASREnabled)
        XCTAssertTrue(settings.cloudASRConsentAccepted)
        XCTAssertTrue(settings.cloudRecognitionEnabled)

        settings.setCloudRecognitionEnabled(false)
        XCTAssertFalse(settings.cloudASREnabled)
        XCTAssertTrue(settings.cloudASRConsentAccepted, "Turning it off does not take back the consent record")
        XCTAssertFalse(settings.cloudRecognitionEnabled)
        XCTAssertFalse(settings.isCloudASRConfigured, "Off means the pipeline does not use it")
    }

    // MARK: Automatic media handling

    func testAutomaticMediaHandlingReplacesTheHiddenValuesAndLeavesTheStoredOnes() throws {
        let stored = AppSettings(
            maxBurnHeight: 1080,
            maxConcurrentDownloads: 5,
            maxConcurrentBurns: 1,
            encodeBackend: .software,
            burnAlwaysH264: true
        )

        let automatic = stored.automaticMediaHandling(outputFormat: .original)
        XCTAssertEqual(automatic.maxConcurrentDownloads, 3)
        XCTAssertEqual(automatic.maxConcurrentBurns, 2)
        XCTAssertEqual(automatic.effectiveMaxConcurrentBurns, 3, "Hardware encoding still gets its extra burn")
        XCTAssertEqual(automatic.encodeBackend, .auto)
        XCTAssertNil(automatic.maxBurnHeight, "The quality picked for the download already sets the size")
        XCTAssertFalse(automatic.burnAlwaysH264)

        // The format picker is what asks for H.264 now.
        XCTAssertTrue(stored.automaticMediaHandling(outputFormat: .mp4H264).burnAlwaysH264)
        for format in [OutputFormat.original, .mp4H265, .mkv] {
            XCTAssertFalse(AppSettings().automaticMediaHandling(outputFormat: format).burnAlwaysH264, "\(format)")
        }

        // Everything else is untouched, and the stored values still round-trip for Windows.
        var expected = automatic
        expected.maxBurnHeight = stored.maxBurnHeight
        expected.maxConcurrentDownloads = stored.maxConcurrentDownloads
        expected.maxConcurrentBurns = stored.maxConcurrentBurns
        expected.encodeBackend = stored.encodeBackend
        expected.burnAlwaysH264 = stored.burnAlwaysH264
        XCTAssertEqual(expected, stored)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(stored))
        XCTAssertEqual(decoded.maxBurnHeight, 1080)
        XCTAssertEqual(decoded.maxConcurrentDownloads, 5)
        XCTAssertEqual(decoded.maxConcurrentBurns, 1)
        XCTAssertEqual(decoded.encodeBackend, .software)
        XCTAssertTrue(decoded.burnAlwaysH264)
    }

    func testTheAppQueueRunsWithAutomaticConcurrencyWhateverIsStored() {
        let stored = AppSettings(maxConcurrentDownloads: 1, maxConcurrentBurns: 1, encodeBackend: .software)

        let cli = QueueManager(engine: NoDownloadEngine(), needsHEVCRelabel: { _ in false })
        cli.syncConcurrency(from: stored)
        XCTAssertEqual(cli.maxConcurrentDownloads, 1, "Without automatic handling the stored values apply (CLI, tests)")
        XCTAssertEqual(cli.maxConcurrentBurns, 1)

        let app = QueueManager(engine: NoDownloadEngine(), needsHEVCRelabel: { _ in false })
        app.usesAutomaticMediaHandling = true
        app.syncConcurrency(from: stored)
        XCTAssertEqual(app.maxConcurrentDownloads, 3)
        XCTAssertEqual(app.maxConcurrentBurns, 2)
    }

    func testTheViewModelTurnsAutomaticMediaHandlingOn() {
        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        XCTAssertTrue(model.queue.usesAutomaticMediaHandling)
        XCTAssertEqual(model.queue.maxConcurrentDownloads, AppSettings.automaticMaxConcurrentDownloads)
        XCTAssertEqual(model.queue.maxConcurrentBurns, AppSettings.automaticMaxConcurrentBurns)
    }

    func testABurnUsesTheAutomaticValuesInsteadOfTheStoredOnes() async throws {
        var stored = AppSettings(localASREnabled: true)
        stored.maxBurnHeight = 1080
        stored.encodeBackend = .software
        stored.burnAlwaysH264 = true

        let automatic = try await burn(settings: stored, automatic: true)
        XCTAssertNil(automatic.maxHeight)
        XCTAssertEqual(automatic.backend, .auto)
        XCTAssertFalse(automatic.alwaysH264, "Keep-the-original output does not force H.264")

        let asStored = try await burn(settings: stored, automatic: false)
        XCTAssertEqual(asStored.maxHeight, 1080)
        XCTAssertEqual(asStored.backend, .software)
        XCTAssertTrue(asStored.alwaysH264)
    }

    // MARK: Precise mode

    func testPreciseModeFromAnOldFileStaysOffOnThisMacButTheKeyStillDecodes() throws {
        let data = Data(#"{"localASREnabled": true, "localASRPreciseModeEnabled": true}"#.utf8)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertTrue(decoded.localASRPreciseModeEnabled, "The key keeps decoding")

        let sanitized = ViewModel.sanitizedForThisMac(decoded)
        XCTAssertFalse(sanitized.localASRPreciseModeEnabled)
        XCTAssertTrue(sanitized.localASREnabled)
        var expected = decoded
        expected.localASRPreciseModeEnabled = false
        XCTAssertEqual(sanitized, expected, "Nothing else changes")
    }

    // MARK: - Helpers

    private func jsonObject(_ settings: AppSettings) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
    }

    private func burn(settings: AppSettings, automatic: Bool) async throws -> RecordingBurner.Call {
        let burner = RecordingBurner()
        let queue = QueueManager(
            engine: NoDownloadEngine(),
            makeTranslator: { _ in PassThroughTranslator() },
            makeBurner: { burner },
            needsHEVCRelabel: { _ in false }
        )
        queue.usesAutomaticMediaHandling = automatic
        let name = "video-\(automatic)"
        let video = directory.appendingPathComponent("\(name).mp4")
        try Data().write(to: video)
        let subtitle = directory.appendingPathComponent("\(name).local-asr.en.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nHello\n".write(to: subtitle, atomically: true, encoding: .utf8)
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        let request = DownloadRequest(
            url: "https://example.com/\(name)",
            videoID: "merge-\(name)",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .forceLocalASR,
            destinationDirectory: directory
        )
        var taskSettings = settings
        taskSettings.translationTargetLanguage = "zh-Hans"
        let id = queue.enqueueReprocess(
            info: VideoInfo(
                sourceURL: request.url, videoID: request.videoID, title: name, durationText: nil,
                thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
            ),
            request: request,
            chineseMode: .burnIn,
            settings: taskSettings,
            existingFiles: [video, subtitle],
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true,
            startImmediately: false
        )
        XCTAssertTrue(queue.start(id: id))
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let call = burner.calls.first { return call }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("The burn never ran; stage \(String(describing: queue.items.first?.stage))")
        throw CancellationError()
    }
}

private final class PassThroughTranslator: SubtitleTranslator, @unchecked Sendable {
    func translate(
        srtFile: URL,
        style: SubtitleStyle,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let output = srtFile.deletingPathExtension().appendingPathExtension("zh.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n你好\n".write(to: output, atomically: true, encoding: .utf8)
        progress(1)
        return output
    }
}

private final class RecordingBurner: SubtitleBurner, @unchecked Sendable {
    struct Call {
        let maxHeight: Int?
        let backend: EncodeBackend
        let alwaysH264: Bool
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var calls: [Call] { lock.withLock { recorded } }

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
        lock.withLock { recorded.append(Call(maxHeight: maxHeight, backend: backend, alwaysH264: alwaysH264)) }
        let output = video.deletingPathExtension().appendingPathExtension("burned.mp4")
        try Data().write(to: output)
        progress(1)
        return output
    }
}

/// Every run reuses files already on disk; a download would be a bug.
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
        throw MoongateError.downloadFailed("not used")
    }
}
