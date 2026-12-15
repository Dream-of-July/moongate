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
        XCTAssertEqual(DockProgress.idle.activeCount, 0)
        XCTAssertNil(DockProgress.idle.fraction)
        let ended = [
            Task(id: UUID(), stage: .done, isStarted: true, overallProgress: 1),
            Task(id: UUID(), stage: .failed("x"), isStarted: true, overallProgress: 0.4),
            Task(id: UUID(), stage: .cancelled, isStarted: true, overallProgress: nil),
            Task(id: UUID(), stage: .cancelling, isStarted: true, overallProgress: 0.7),
            Task(id: UUID(), stage: .queued, isStarted: false, overallProgress: nil),
        ]
        XCTAssertEqual(DockProgress.make(from: ended), .idle,
                       "Ended, cancelling and never-started tasks leave the Dock plain")
    }

    func testActiveTasksAverageTheirProgress() {
        let state = DockProgress.make(from: [
            Task(id: UUID(), stage: .downloading, isStarted: true, overallProgress: 0.5),
            Task(id: UUID(), stage: .translating, isStarted: true, overallProgress: 0.25),
            Task(id: UUID(), stage: .burning, isStarted: true, overallProgress: 0.9),
            Task(id: UUID(), stage: .queued, isStarted: true, overallProgress: nil),
            Task(id: UUID(), stage: .done, isStarted: true, overallProgress: 1),
        ])
        XCTAssertEqual(state.activeCount, 4)
        // (0.5 + 0.25 + 0.9 + 0) / 4 = 0.4125, shown in whole percents.
        XCTAssertEqual(try XCTUnwrap(state.fraction), 0.41, accuracy: 1e-9)
    }

    func testProgressIsClampedAndIgnoresNonsense() {
        let state = DockProgress.make(from: [
            Task(id: UUID(), stage: .downloading, isStarted: true, overallProgress: 1.7),
            Task(id: UUID(), stage: .downloading, isStarted: true, overallProgress: -0.3),
            Task(id: UUID(), stage: .downloading, isStarted: true, overallProgress: .nan),
        ])
        XCTAssertEqual(try XCTUnwrap(state.fraction), 0.33, accuracy: 1e-9)
    }

    func testSmallProgressStepsDoNotCountAsAChange() {
        let a = DockProgress.make(from: [Task(id: UUID(), stage: .downloading, isStarted: true, overallProgress: 0.501)])
        let b = DockProgress.make(from: [Task(id: UUID(), stage: .downloading, isStarted: true, overallProgress: 0.503)])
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
        XCTAssertEqual(draft.dockProgressTask, Task(id: id, stage: .queued, isStarted: false, overallProgress: draft.overallProgress))
        XCTAssertEqual(DockProgress.make(from: queue.items.map(\.dockProgressTask)), .idle,
                       "A draft nobody started is not work in progress")
    }

    func testAFinishingTaskNeverPullsTheBarBack() {
        let a = UUID(), b = UUID()
        var batch = DockProgressBatch()
        let running = batch.update([
            Task(id: a, stage: .burning, isStarted: true, overallProgress: 0.9),
            Task(id: b, stage: .downloading, isStarted: true, overallProgress: 0.1),
        ])
        XCTAssertEqual(try XCTUnwrap(running.fraction), 0.5, accuracy: 1e-9)

        let aDone = batch.update([
            Task(id: a, stage: .done, isStarted: true, overallProgress: 1),
            Task(id: b, stage: .downloading, isStarted: true, overallProgress: 0.1),
        ])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(aDone.fraction), try XCTUnwrap(running.fraction),
                                    "A finishing must not move the bar backwards")
        XCTAssertEqual(try XCTUnwrap(aDone.fraction), 0.55, accuracy: 1e-9)
        XCTAssertEqual(aDone.activeCount, 1)

        // Ended in other ways, or removed from the queue, still counts as finished.
        let bFailedAndAGone = batch.update([
            Task(id: b, stage: .failed("x"), isStarted: true, overallProgress: 0.1),
            Task(id: UUID(), stage: .downloading, isStarted: true, overallProgress: 0),
        ])
        XCTAssertEqual(try XCTUnwrap(bFailedAndAGone.fraction), 0.67, accuracy: 1e-9)
    }

    func testQueuedTasksOfABatchRiseMonotonicallyAsTheyComplete() {
        let ids = (0..<4).map { _ in UUID() }
        var batch = DockProgressBatch()
        var last = 0.0
        // Two run at a time, the rest wait; each completes in turn.
        for finished in 0...3 {
            for step in stride(from: 0.0, through: 1.0, by: 0.25) {
                let tasks = ids.enumerated().map { index, id -> Task in
                    if index < finished { return Task(id: id, stage: .done, isStarted: true, overallProgress: 1) }
                    if index == finished { return Task(id: id, stage: .downloading, isStarted: true, overallProgress: step) }
                    return Task(id: id, stage: .queued, isStarted: true, overallProgress: nil)
                }
                let fraction = try! XCTUnwrap(batch.update(tasks).fraction)
                XCTAssertGreaterThanOrEqual(fraction, last - 1e-9, "finished \(finished), step \(step)")
                last = fraction
            }
        }
        XCTAssertEqual(last, 1, accuracy: 1e-9)
    }

    func testTheBatchStartsOverAfterTheQueueGoesIdle() {
        let a = UUID(), b = UUID()
        var batch = DockProgressBatch()
        _ = batch.update([Task(id: a, stage: .downloading, isStarted: true, overallProgress: 0.8)])
        XCTAssertEqual(batch.update([Task(id: a, stage: .done, isStarted: true, overallProgress: 1)]), .idle)
        XCTAssertTrue(batch.members.isEmpty)

        let next = batch.update([
            Task(id: a, stage: .done, isStarted: true, overallProgress: 1),
            Task(id: b, stage: .downloading, isStarted: true, overallProgress: 0.2),
        ])
        XCTAssertEqual(try XCTUnwrap(next.fraction), 0.2, accuracy: 1e-9,
                       "A task from the last batch does not inflate the new one")
        XCTAssertEqual(batch.members, [b])
    }

    func testControllerKeepsTheBatchAcrossUpdates() async throws {
        let subject = PassthroughSubject<[Task], Never>()
        var rendered: [DockProgress] = []
        let controller = DockProgressController(tasks: subject.eraseToAnyPublisher()) { rendered.append($0) }
        let a = UUID(), b = UUID()

        subject.send([
            Task(id: a, stage: .burning, isStarted: true, overallProgress: 0.9),
            Task(id: b, stage: .downloading, isStarted: true, overallProgress: 0.1),
        ])
        try await _Concurrency.Task.sleep(nanoseconds: 700_000_000)
        subject.send([
            Task(id: a, stage: .done, isStarted: true, overallProgress: 1),
            Task(id: b, stage: .downloading, isStarted: true, overallProgress: 0.1),
        ])
        try await _Concurrency.Task.sleep(nanoseconds: 1_200_000_000)

        XCTAssertEqual(rendered.compactMap(\.fraction), [0.5, 0.55])
        XCTAssertEqual(controller.shown.activeCount, 1)
    }

    func testControllerRedrawsAtMostTwiceASecondAndLandsTheLatestState() async throws {
        let subject = PassthroughSubject<[Task], Never>()
        var rendered: [DockProgress] = []
        let controller = DockProgressController(tasks: subject.eraseToAnyPublisher()) { rendered.append($0) }

        let taskID = UUID()
        for step in 1...20 {
            subject.send([Task(id: taskID, stage: .downloading, isStarted: true, overallProgress: Double(step) / 20)])
            try await _Concurrency.Task.sleep(nanoseconds: 5_000_000)
        }
        try await _Concurrency.Task.sleep(nanoseconds: 1_200_000_000)

        XCTAssertLessThanOrEqual(rendered.count, 3, "20 updates in ~0.1 s redraw at most twice (plus slack)")
        XCTAssertEqual(rendered.last?.fraction, 1)
        XCTAssertEqual(controller.shown.activeCount, 1)

        subject.send([Task(id: taskID, stage: .done, isStarted: true, overallProgress: 1)])
        try await _Concurrency.Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(rendered.last, .idle, "Idle clears the tile")
        XCTAssertTrue(controller.shown.isIdle)
    }

    /// The tile has the bar only: a red badge reads as "something waits for you".
    func testTheDockTileHasNoBadge() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate/DockProgressController.swift"))
        XCTAssertTrue(source.contains("tile.badgeLabel = nil"))
        XCTAssertFalse(source.contains("var badgeLabel"))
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
