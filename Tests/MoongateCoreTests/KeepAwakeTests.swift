import Combine
import XCTest
@testable import Moongate
@testable import MoongateCore

private final class TestClock {
    var now = Date(timeIntervalSince1970: 1_000_000)
    func advance(minutes: Double) { now += minutes * 60 }
}

final class KeepAwakeTrackerTests: XCTestCase {
    private let clock = TestClock()
    private let id = UUID()

    private func makeTracker() -> KeepAwakeTracker {
        KeepAwakeTracker(now: { [clock] in clock.now })
    }

    private func task(
        _ id: UUID? = nil,
        running: Bool = true,
        stage: String = "downloading",
        progress: Double? = 0.1
    ) -> KeepAwakeTracker.TaskActivity {
        KeepAwakeTracker.TaskActivity(id: id ?? self.id, isRunning: running, stage: stage, progress: progress)
    }

    func testStartPauseResumeAndFinish() {
        var tracker = makeTracker()
        XCTAssertFalse(tracker.shouldStayAwake)

        tracker.update([task(running: false, stage: "queued", progress: nil)])
        XCTAssertFalse(tracker.shouldStayAwake, "A draft does not keep the Mac awake")
        tracker.update([task()])
        XCTAssertTrue(tracker.shouldStayAwake)
        tracker.update([task(running: false)])
        XCTAssertFalse(tracker.shouldStayAwake, "Paused")
        clock.advance(minutes: 120)
        tracker.update([task()])
        XCTAssertTrue(tracker.shouldStayAwake, "Resuming starts a fresh period even at the same progress")
        tracker.update([task(running: false, stage: "done", progress: nil)])
        XCTAssertFalse(tracker.shouldStayAwake)
        tracker.update([])
        XCTAssertFalse(tracker.shouldStayAwake)
    }

    func testStalledTaskStopsCountingUntilItMovesAgain() {
        var tracker = makeTracker()
        tracker.update([task()])
        clock.advance(minutes: 20)
        tracker.update([task()])
        XCTAssertTrue(tracker.shouldStayAwake)
        clock.advance(minutes: 9)
        XCTAssertTrue(tracker.shouldStayAwake)
        clock.advance(minutes: 1)
        XCTAssertFalse(tracker.shouldStayAwake, "Repeating the same state is not progress")

        tracker.update([task(progress: 0.2)])
        XCTAssertTrue(tracker.shouldStayAwake)
        clock.advance(minutes: 30)
        XCTAssertFalse(tracker.shouldStayAwake)
        tracker.update([task(stage: "translating", progress: 0.2)])
        XCTAssertTrue(tracker.shouldStayAwake, "A new stage counts as movement")
    }

    func testArrivingDataKeepsADownloadWithoutPercentageAlive() {
        var tracker = makeTracker()
        func download(ticks: Int) -> KeepAwakeTracker.TaskActivity {
            .init(id: id, isRunning: true, stage: "downloading", progress: nil, transferTicks: ticks)
        }
        tracker.update([download(ticks: 1)])
        clock.advance(minutes: 29)
        tracker.update([download(ticks: 2)])
        clock.advance(minutes: 29)
        XCTAssertTrue(tracker.shouldStayAwake)
        tracker.update([download(ticks: 2)])
        clock.advance(minutes: 1)
        XCTAssertFalse(tracker.shouldStayAwake, "A hung process reports no data and still times out")
    }

    func testOneMovingTaskIsEnough() {
        var tracker = makeTracker()
        let other = UUID()
        tracker.update([task(), task(other)])
        clock.advance(minutes: 29)
        tracker.update([task(), task(other, progress: 0.5)])
        clock.advance(minutes: 5)
        XCTAssertTrue(tracker.shouldStayAwake)
        tracker.update([task()])
        XCTAssertFalse(tracker.shouldStayAwake)
    }
}

@MainActor
final class QueueKeepAwakeTests: XCTestCase {
    func testHoldsExactlyOneActivityAndReleasesIt() {
        let clock = TestClock()
        let activities = PassthroughSubject<[KeepAwakeTracker.TaskActivity], Never>()
        var begun = 0
        var ended = 0
        let keepAwake = QueueKeepAwake(
            activities: activities.eraseToAnyPublisher(),
            tracker: KeepAwakeTracker(now: { clock.now }),
            beginActivity: {
                begun += 1
                return { ended += 1 }
            }
        )
        let id = UUID()
        func send(running: Bool, progress: Double) {
            activities.send([.init(id: id, isRunning: running, stage: "downloading", progress: progress)])
        }

        send(running: false, progress: 0)
        XCTAssertEqual(begun, 0)
        send(running: true, progress: 0.1)
        send(running: true, progress: 0.2)
        XCTAssertEqual(begun, 1)
        XCTAssertTrue(keepAwake.isHoldingActivity)
        send(running: false, progress: 0.2)
        XCTAssertEqual(ended, 1)
        XCTAssertFalse(keepAwake.isHoldingActivity)

        send(running: true, progress: 0.2)
        clock.advance(minutes: 31)
        keepAwake.reevaluate()
        XCTAssertEqual(begun, 2)
        XCTAssertEqual(ended, 2, "A stall is noticed by the timer, without any queue change")
    }

    func testOnlyRunningQueueItemsCount() {
        var item = makeItem()
        XCTAssertFalse(item.keepAwakeActivity.isRunning, "A draft is not running")

        item.task = Task {}
        XCTAssertTrue(item.keepAwakeActivity.isRunning)
        for stage in [QueueManager.ItemStage.downloading, .translating, .burning] {
            item.stage = stage
            item.isPaused = false
            XCTAssertTrue(item.keepAwakeActivity.isRunning)
            item.isPaused = true
            XCTAssertFalse(item.keepAwakeActivity.isRunning)
        }
        item.isPaused = false
        for stage in [QueueManager.ItemStage.cancelling, .done, .failed("x"), .cancelled] {
            item.stage = stage
            XCTAssertFalse(item.keepAwakeActivity.isRunning)
        }
    }

    func testPhaseAndProgressChangesAreMovementButSpeedIsNot() {
        var item = makeItem()
        item.stage = .downloading
        item.progress = 0.3
        let before = item.keepAwakeActivity
        item.speedText = "1 MB/s"
        item.remainingSeconds = 12
        XCTAssertEqual(item.keepAwakeActivity, before)
        item.progressPhase = .transcode
        XCTAssertNotEqual(item.keepAwakeActivity, before)
        item.progressPhase = nil
        item.progress = 0.31
        XCTAssertNotEqual(item.keepAwakeActivity, before)
    }

    func testOnlyARealSpeedCountsAsData() {
        for text in ["1.23MiB/s", " 512.00KiB/s", "3B/s"] {
            XCTAssertTrue(QueueManager.reportsDataTransfer(speedText: text), text)
        }
        for text in [nil, "", "0.00B/s", "Unknown B/s", "N/A"] {
            XCTAssertFalse(QueueManager.reportsDataTransfer(speedText: text), text ?? "nil")
        }
    }

    func testDownloadCallbacksWithoutPercentageReachTheSnapshot() async throws {
        let engine = UnknownSizeEngine()
        let queue = QueueManager(engine: engine)
        let item = makeItem()
        let id = queue.enqueue(
            info: item.info, request: item.request, chineseMode: .off, settings: AppSettings()
        )
        defer { queue.cancel(id) }
        for _ in 0..<200 where queue.items.first?.transferTicks != 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let running = try XCTUnwrap(queue.items.first)
        XCTAssertNil(running.progress)
        XCTAssertEqual(running.keepAwakeActivity.transferTicks, 2, "The 0.00B/s callback is not data")
    }

    private func makeItem() -> QueueManager.QueueItem {
        QueueManager.QueueItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: "Fixture",
            thumbnailURL: nil,
            info: VideoInfo(
                sourceURL: "https://example.com/v", videoID: "v", title: "Fixture",
                durationText: nil, thumbnailURL: nil, uploader: nil, formats: [], subtitles: []
            ),
            request: DownloadRequest(
                url: "https://example.com/v", videoID: "v", formatID: "best",
                subtitleLangs: [], autoSubtitleLangs: [],
                destinationDirectory: FileManager.default.temporaryDirectory
            ),
            chineseMode: .off,
            settings: AppSettings(),
            stage: .queued,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false),
            workPlan: TaskWorkPlan(
                shouldExtractAudio: false, shouldRunASR: false, shouldSegmentSubtitles: false,
                shouldTranscode: false, shouldTranslate: false, shouldBurn: false
            ),
            resultFiles: [],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
    }
}

/// Reports data without a percentage, as yt-dlp's own downloader does for a file of unknown size, then waits.
private struct UnknownSizeEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.cancelled }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        for speed in ["1.00MiB/s", "0.00B/s", "2.00MiB/s"] {
            progress(DownloadProgress(phase: .downloading, speedText: speed))
        }
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return DownloadResult(files: [])
    }
    func fetchSubtitleText(
        url: String, preferredLanguages: [String], control: TaskControlToken?
    ) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}
