import XCTest
import MoongateMobileCore
@testable import MoongateCore
@testable import Moongate

final class DownloadSpaceCheckTests: XCTestCase {
    private let folder = URL(fileURLWithPath: "/nonexistent/moongate-space-check")

    func testRequiredIsTheEstimateTimesTheFactor() {
        XCTAssertEqual(DownloadSpaceCheck.requiredFactor, 2.2)
        XCTAssertEqual(DownloadSpaceCheck.requiredBytes(estimatedBytes: 1_000), 2_200)
        XCTAssertEqual(DownloadSpaceCheck.requiredBytes(estimatedBytes: 0), 0)
        XCTAssertEqual(DownloadSpaceCheck.requiredBytes(estimatedBytes: .max), .max)
    }

    func testShortfallOnlyWhenBothNumbersAreKnownAndTooSmall() {
        XCTAssertEqual(
            DownloadSpaceCheck.shortfall(estimatedBytes: 1_000, destinationDirectory: folder) { _ in 2_199 },
            DownloadSpaceCheck.Shortfall(required: 2_200, available: 2_199)
        )
        XCTAssertNil(DownloadSpaceCheck.shortfall(estimatedBytes: 1_000, destinationDirectory: folder) { _ in 2_200 })
        XCTAssertNil(DownloadSpaceCheck.shortfall(estimatedBytes: nil, destinationDirectory: folder) { _ in 0 },
                     "unknown size: no check")
        XCTAssertNil(DownloadSpaceCheck.shortfall(estimatedBytes: 0, destinationDirectory: folder) { _ in 0 })
        XCTAssertNil(DownloadSpaceCheck.shortfall(estimatedBytes: 1_000, destinationDirectory: folder) { _ in nil },
                     "a disk that does not say: no check")
    }

    func testTheCheckAsksAboutTheDestinationFolder() {
        var asked: [URL] = []
        _ = DownloadSpaceCheck.shortfall(estimatedBytes: 10, destinationDirectory: folder) { url in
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

    private func info(estimatedBytes: Int64?) -> VideoInfo {
        VideoInfo(
            sourceURL: link, videoID: "space-preflight", title: "Space preflight",
            durationText: nil, thumbnailURL: nil, uploader: nil,
            formats: [
                FormatChoice(id: "tier-1080", label: "1080p", detail: "≈ 1000 MB", estimatedBytes: estimatedBytes),
                FormatChoice(id: "audio", label: "Audio", isAudioOnly: true),
            ],
            subtitles: []
        )
    }

    private func request() -> DownloadRequest {
        DownloadRequest(
            url: link, videoID: "space-preflight", formatID: "tier-1080",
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
        XCTAssertEqual(queue.items.first(where: { $0.id == id })?.request.formatID, "tier-1080", "format unchanged")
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
