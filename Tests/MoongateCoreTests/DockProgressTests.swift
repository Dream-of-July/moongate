import Combine
import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

@MainActor
final class DockProgressTests: XCTestCase {
    private typealias Task = DockProgress.Task

    func testIdleQueueShowsNothing() {
        XCTAssertEqual(DockProgress.make(from: []), .idle)
        XCTAssertNil(DockProgress.idle.badgeLabel)
        XCTAssertNil(DockProgress.idle.fraction)
        let ended = [
            Task(stage: .done, isStarted: true, overallProgress: 1),
            Task(stage: .failed("x"), isStarted: true, overallProgress: 0.4),
            Task(stage: .cancelled, isStarted: true, overallProgress: nil),
            Task(stage: .cancelling, isStarted: true, overallProgress: 0.7),
            Task(stage: .queued, isStarted: false, overallProgress: nil),
        ]
        XCTAssertEqual(DockProgress.make(from: ended), .idle,
                       "Ended, cancelling and never-started tasks leave the Dock plain")
    }

    func testActiveTasksAverageTheirProgressAndCountInTheBadge() {
        let state = DockProgress.make(from: [
            Task(stage: .downloading, isStarted: true, overallProgress: 0.5),
            Task(stage: .translating, isStarted: true, overallProgress: 0.25),
            Task(stage: .burning, isStarted: true, overallProgress: 0.9),
            Task(stage: .queued, isStarted: true, overallProgress: nil),
            Task(stage: .done, isStarted: true, overallProgress: 1),
        ])
        XCTAssertEqual(state.activeCount, 4)
        XCTAssertEqual(state.badgeLabel, "4")
        // (0.5 + 0.25 + 0.9 + 0) / 4 = 0.4125, shown in whole percents.
        XCTAssertEqual(try XCTUnwrap(state.fraction), 0.41, accuracy: 1e-9)
    }

    func testProgressIsClampedAndIgnoresNonsense() {
        let state = DockProgress.make(from: [
            Task(stage: .downloading, isStarted: true, overallProgress: 1.7),
            Task(stage: .downloading, isStarted: true, overallProgress: -0.3),
            Task(stage: .downloading, isStarted: true, overallProgress: .nan),
        ])
        XCTAssertEqual(try XCTUnwrap(state.fraction), 0.33, accuracy: 1e-9)
    }

    func testSmallProgressStepsDoNotCountAsAChange() {
        let a = DockProgress.make(from: [Task(stage: .downloading, isStarted: true, overallProgress: 0.501)])
        let b = DockProgress.make(from: [Task(stage: .downloading, isStarted: true, overallProgress: 0.503)])
        XCTAssertEqual(a, b)
    }

    func testQueueItemsMapToDockTasks() throws {
        let queue = QueueManager(engine: UnusedEngine())
        let id = queue.enqueue(
            info: VideoInfo(
                sourceURL: "https://example.com/v", videoID: "dock", title: "Dock", durationText: nil,
                thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
            ),
            request: DownloadRequest(
                url: "https://example.com/v", videoID: "dock", formatID: "best",
                subtitleLangs: [], autoSubtitleLangs: [],
                destinationDirectory: FileManager.default.temporaryDirectory
            ),
            chineseMode: .off,
            settings: AppSettings(),
            startImmediately: false
        )
        let draft = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertEqual(draft.dockProgressTask, Task(stage: .queued, isStarted: false, overallProgress: draft.overallProgress))
        XCTAssertEqual(DockProgress.make(from: queue.items.map(\.dockProgressTask)), .idle,
                       "A draft nobody started is not work in progress")
    }

    func testControllerRedrawsAtMostTwiceASecondAndLandsTheLatestState() async throws {
        let subject = PassthroughSubject<[Task], Never>()
        var rendered: [DockProgress] = []
        let controller = DockProgressController(tasks: subject.eraseToAnyPublisher()) { rendered.append($0) }

        for step in 1...20 {
            subject.send([Task(stage: .downloading, isStarted: true, overallProgress: Double(step) / 20)])
            try await _Concurrency.Task.sleep(nanoseconds: 5_000_000)
        }
        try await _Concurrency.Task.sleep(nanoseconds: 1_200_000_000)

        XCTAssertLessThanOrEqual(rendered.count, 3, "20 updates in ~0.1 s redraw at most twice (plus slack)")
        XCTAssertEqual(rendered.last?.fraction, 1)
        XCTAssertEqual(controller.shown.badgeLabel, "1")

        subject.send([Task(stage: .done, isStarted: true, overallProgress: 1)])
        try await _Concurrency.Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(rendered.last, .idle, "Idle clears the tile")
        XCTAssertNil(controller.shown.badgeLabel)
    }
}

private struct UnusedEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult { throw MoongateError.downloadFailed("not used") }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}
