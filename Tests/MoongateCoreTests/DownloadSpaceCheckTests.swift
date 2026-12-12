import XCTest
import MoongateMobileCore
@testable import MoongateCore
@testable import Moongate

final class DownloadSpaceCheckTests: XCTestCase {
    private let folder = URL(fileURLWithPath: "/nonexistent/moongate-space-check")

    private let tier = YtDlpEngine.videoTierFormatSelector(height: 1080)

    func testRequiredIsTheEstimateTimesTheFactor() {
        XCTAssertEqual(DownloadSpaceCheck.mergedFactor, 2.2)
        XCTAssertEqual(DownloadSpaceCheck.singleFileFactor, 1.1)
        XCTAssertEqual(DownloadSpaceCheck.requiredBytes(estimatedBytes: 1_000, factor: 2.2), 2_200)
        XCTAssertEqual(DownloadSpaceCheck.requiredBytes(estimatedBytes: 1_000, factor: 1.1), 1_100)
        XCTAssertEqual(DownloadSpaceCheck.requiredBytes(estimatedBytes: 0, factor: 2.2), 0)
        XCTAssertEqual(DownloadSpaceCheck.requiredBytes(estimatedBytes: .max, factor: 2.2), .max)
    }

    func testMergedFormatsNeedRoomForBothPartsAndSingleFilesOnlyForThemselves() {
        XCTAssertEqual(DownloadSpaceCheck.requiredFactor(formatID: tier), 2.2, "a quality tier merges video and audio")
        XCTAssertEqual(DownloadSpaceCheck.requiredFactor(formatID: "137+140"), 2.2, "an exact merged pair")
        XCTAssertEqual(DownloadSpaceCheck.requiredFactor(formatID: "best"), 1.1, "a direct link's original file")
        XCTAssertEqual(DownloadSpaceCheck.requiredFactor(formatID: "18"), 1.1, "an exact single format")
    }

    func testADirectFileThatFitsIsNotBlocked() {
        // 4 GB original file with 8 GB free: the old merged factor would have asked for 8.8 GB.
        XCTAssertNil(DownloadSpaceCheck.shortfall(
            estimatedBytes: 4_000_000_000, formatID: "best", destinationDirectory: folder
        ) { _ in 8_000_000_000 })
        XCTAssertEqual(
            DownloadSpaceCheck.shortfall(estimatedBytes: 4_000_000_000, formatID: "best", destinationDirectory: folder) { _ in 4_000_000_000 },
            DownloadSpaceCheck.Shortfall(required: 4_400_000_000, available: 4_000_000_000)
        )
        XCTAssertEqual(
            DownloadSpaceCheck.shortfall(estimatedBytes: 4_000_000_000, formatID: tier, destinationDirectory: folder) { _ in 8_000_000_000 },
            DownloadSpaceCheck.Shortfall(required: 8_800_000_000, available: 8_000_000_000)
        )
    }

    func testShortfallOnlyWhenBothNumbersAreKnownAndTooSmall() {
        XCTAssertEqual(
            DownloadSpaceCheck.shortfall(estimatedBytes: 1_000, formatID: tier, destinationDirectory: folder) { _ in 2_199 },
            DownloadSpaceCheck.Shortfall(required: 2_200, available: 2_199)
        )
        XCTAssertNil(DownloadSpaceCheck.shortfall(estimatedBytes: 1_000, formatID: tier, destinationDirectory: folder) { _ in 2_200 })
        XCTAssertNil(DownloadSpaceCheck.shortfall(estimatedBytes: nil, formatID: tier, destinationDirectory: folder) { _ in 0 },
                     "unknown size: no check")
        XCTAssertNil(DownloadSpaceCheck.shortfall(estimatedBytes: 0, formatID: tier, destinationDirectory: folder) { _ in 0 })
        XCTAssertNil(DownloadSpaceCheck.shortfall(estimatedBytes: 1_000, formatID: tier, destinationDirectory: folder) { _ in nil },
                     "a disk that does not say: no check")
    }

    func testTheCheckAsksAboutTheDestinationFolder() {
        var asked: [URL] = []
        _ = DownloadSpaceCheck.shortfall(estimatedBytes: 10, formatID: tier, destinationDirectory: folder) { url in
            asked.append(url)
            return 1
        }
        XCTAssertEqual(asked, [folder])
    }

    func testMessageIsOneLocalizedLineInEveryLanguage() {
        let saved = CoreL10n.language
        defer { CoreL10n.setLanguage(saved) }
        let shortfall = DownloadSpaceCheck.Shortfall(required: 3_200_000_000, available: 1_100_000_000)
        let needed = ByteCountFormatter.string(fromByteCount: 3_200_000_000, countStyle: .file)
        let left = ByteCountFormatter.string(fromByteCount: 1_100_000_000, countStyle: .file)
        let expected: [ResolvedLanguage: String] = [
            .en: "Not enough disk space to download: about \(needed) needed, \(left) left.",
            .zhHans: "磁盘空间不够下载：大约需要 \(needed)，只剩 \(left)。",
            .zhHant: "磁碟空間不夠下載：大約需要 \(needed)，只剩 \(left)。",
        ]
        for language in ResolvedLanguage.allCases {
            CoreL10n.setLanguage(language)
            let message = DownloadSpaceCheck.message(for: shortfall)
            XCTAssertEqual(message, expected[language], "\(language)")
            XCTAssertFalse(message.contains("\n"))
        }
    }

    func testTierSizesBecomeTheEstimateAndTheDetailIsUnchanged() async {
        let json: [String: Any] = [
            "id": "space-check",
            "title": "Space check",
            "formats": [
                ["format_id": "137", "vcodec": "avc1", "height": 1080, "tbr": 4000.0, "filesize": 50_000_000.0, "ext": "mp4"],
                ["format_id": "136", "vcodec": "avc1", "height": 720, "tbr": 2000.0, "filesize_approx": 20_000_000.0, "ext": "mp4"],
                ["format_id": "135", "vcodec": "avc1", "height": 480, "tbr": 1000.0, "ext": "mp4"],
                ["format_id": "140", "vcodec": "none", "acodec": "mp4a", "abr": 128.0, "filesize": 2_000_000.0, "ext": "m4a"],
            ],
        ]
        let info = await YtDlpEngine()._testBuildVideoInfo(sourceURL: "https://www.youtube.com/watch?v=space-check", json: json)
        let byHeight = Dictionary(uniqueKeysWithValues: info.formats.map { ($0.label, $0) })
        XCTAssertEqual(byHeight["1080p"]?.estimatedBytes, 52_000_000)
        XCTAssertEqual(byHeight["1080p"]?.detail, "≈ 50 MB")
        XCTAssertEqual(byHeight["720p"]?.estimatedBytes, 22_000_000)
        XCTAssertEqual(byHeight["720p"]?.detail, "≈ 21 MB")
        XCTAssertNil(byHeight["480p"]?.estimatedBytes, "no size reported: no estimate")
        XCTAssertNil(byHeight["480p"]?.detail)
        XCTAssertNil(info.formats.first(where: \.isAudioOnly)?.estimatedBytes)
    }
}

/// The queue fails the item with the one line, and never calls the engine.
@MainActor
final class DownloadSpacePreflightQueueTests: XCTestCase {
    private actor CountingEngine: DownloadEngine {
        private(set) var downloads = 0

        func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
        func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
        func download(
            _ request: DownloadRequest,
            control: TaskControlToken?,
            progress: @escaping @Sendable (DownloadProgress) -> Void
        ) async throws -> DownloadResult {
            downloads += 1
            return DownloadResult(files: [])
        }
        func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
        nonisolated func invalidateInfoCache(for url: String) {}
    }

    private let link = "https://www.youtube.com/watch?v=space-preflight"
    private let destination = URL(fileURLWithPath: "/nonexistent/moongate-space-preflight")

    private let tier = YtDlpEngine.videoTierFormatSelector(height: 1080)

    private func info(estimatedBytes: Int64?, formatID: String? = nil) -> VideoInfo {
        VideoInfo(
            sourceURL: link, videoID: "space-preflight", title: "Space preflight",
            durationText: nil, thumbnailURL: nil, uploader: nil,
            formats: [
                FormatChoice(id: formatID ?? tier, label: "1080p", detail: "≈ 1000 MB", estimatedBytes: estimatedBytes),
                FormatChoice(id: "audio", label: "Audio", isAudioOnly: true),
            ],
            subtitles: []
        )
    }

    private func request(formatID: String? = nil) -> DownloadRequest {
        DownloadRequest(
            url: link, videoID: "space-preflight", formatID: formatID ?? tier,
            subtitleLangs: [], autoSubtitleLangs: [], destinationDirectory: destination
        )
    }

    private func waitForEnd(of id: UUID, in queue: QueueManager) async throws -> QueueManager.ItemStage? {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let stage = queue.items.first(where: { $0.id == id })?.stage
            switch stage {
            case .failed?, .done?, .cancelled?: return stage
            default: try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        return queue.items.first(where: { $0.id == id })?.stage
    }

    func testShortDiskFailsTheItemBeforeAnyDownload() async throws {
        let engine = CountingEngine()
        let queue = QueueManager(engine: engine)
        var asked: [URL] = []
        queue.availableCapacity = { url in
            asked.append(url)
            return 1_000_000_000
        }
        let id = queue.enqueue(
            info: info(estimatedBytes: 1_000_000_000), request: request(), chineseMode: .off, settings: AppSettings()
        )
        let stage = try await waitForEnd(of: id, in: queue)
        let expected = DownloadSpaceCheck.message(
            for: DownloadSpaceCheck.Shortfall(required: 2_200_000_000, available: 1_000_000_000)
        )
        guard case .failed(let reason)? = stage else {
            return XCTFail("expected a failure, got \(String(describing: stage))")
        }
        XCTAssertEqual(reason, expected)
        XCTAssertEqual(asked, [destination])
        let downloads = await engine.downloads
        XCTAssertEqual(downloads, 0, "no download starts")
        XCTAssertEqual(queue.items.first(where: { $0.id == id })?.request.formatID, tier, "format unchanged")
    }

    func testADirectFileWithRoomForItselfDownloads() async throws {
        // 1 GB original file, 1.5 GB free: enough for a single file, though not for a merge.
        let engine = CountingEngine()
        let queue = QueueManager(engine: engine)
        queue.availableCapacity = { _ in 1_500_000_000 }
        let id = queue.enqueue(
            info: info(estimatedBytes: 1_000_000_000, formatID: "best"), request: request(formatID: "best"),
            chineseMode: .off, settings: AppSettings()
        )
        _ = try await waitForEnd(of: id, in: queue)
        let downloads = await engine.downloads
        XCTAssertEqual(downloads, 1)
    }

    func testEnoughSpaceOrUnknownSizeDownloadsAsBefore() async throws {
        for (estimate, free) in [(Int64?.some(1_000), Int64?.some(10_000)), (nil, 0), (1_000, nil)] {
            let engine = CountingEngine()
            let queue = QueueManager(engine: engine)
            queue.availableCapacity = { _ in free }
            let id = queue.enqueue(info: info(estimatedBytes: estimate), request: request(), chineseMode: .off, settings: AppSettings())
            _ = try await waitForEnd(of: id, in: queue)
            let downloads = await engine.downloads
            XCTAssertEqual(downloads, 1, "estimate \(String(describing: estimate)), free \(String(describing: free))")
        }
    }
}
