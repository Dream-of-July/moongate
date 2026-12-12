import Combine
import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// The app's `QueueManager` mirrors MoongateCore's `PipelineRunner` (M4b S3). Every runner
/// change is published exactly once, and the completion notice comes after that publish.
@MainActor
final class QueueManagerAdapterTests: XCTestCase {
    func testEachRunnerMutationPublishesOnceAndNotifiesCompletionOnce() throws {
        let recorder = CompletionRecorder()
        let queue = QueueManager(
            engine: UnusedEngine(),
            completionNotifier: recorder,
            needsHEVCRelabel: { _ in false }
        )
        var runnerChanges = 0
        let mirror = queue.runner.onChange
        queue.runner.onChange = { items in
            runnerChanges += 1
            mirror?(items)
        }
        var published: [[QueueManager.QueueItem]] = []
        var willChange = 0
        var subscriptions = Set<AnyCancellable>()
        queue.$items.dropFirst().sink { published.append($0) }.store(in: &subscriptions)
        queue.objectWillChange.sink { willChange += 1 }.store(in: &subscriptions)
        recorder.onNotify = { recorder.publishedAtNotify = published.count }

        let first = queue.enqueue(info: info("first"), request: request("first"), chineseMode: .off,
                                  settings: AppSettings(), startImmediately: false)
        let second = queue.enqueue(info: info("second"), request: request("second"), chineseMode: .off,
                                   settings: AppSettings(), startImmediately: false)
        XCTAssertEqual(runnerChanges, 2)
        XCTAssertEqual(published.count, 2)
        XCTAssertEqual(willChange, 2)
        XCTAssertEqual(published.last?.map(\.id), [first, second])
        XCTAssertEqual(queue.items.map(\.id), queue.runner.items.map(\.id))

        // A write on the adapter changes the runner once and is published once, not echoed back.
        let index = try XCTUnwrap(queue.items.firstIndex { $0.id == second })
        queue.items[index].stage = .done
        XCTAssertEqual(runnerChanges, 3)
        XCTAssertEqual(published.count, 3)
        XCTAssertEqual(willChange, 3)
        XCTAssertEqual(queue.runner.items.first { $0.id == second }?.stage, .done)
        XCTAssertTrue(recorder.notifications.isEmpty, "The first task is still open")

        // Cancelling the waiting draft is one runner mutation that settles the whole queue.
        queue.cancel(first)
        XCTAssertEqual(runnerChanges, 4)
        XCTAssertEqual(published.count, 4)
        XCTAssertEqual(willChange, 4)
        XCTAssertEqual(published.last?.first { $0.id == first }?.stage, .cancelled)
        XCTAssertEqual(recorder.notifications.count, 1)
        XCTAssertEqual(recorder.publishedAtNotify, 4, "Subscribers see the change before the notice")
        let notice = try XCTUnwrap(recorder.notifications.first)
        XCTAssertEqual(notice.completedCount, 1)
        XCTAssertEqual(notice.cancelledCount, 1)
        XCTAssertEqual(notice.titles, ["second"])

        // Later changes publish once each and do not notify again.
        queue.remove(first)
        XCTAssertEqual(runnerChanges, 5)
        XCTAssertEqual(published.count, 5)
        XCTAssertEqual(queue.items.map(\.id), [second])
        XCTAssertEqual(recorder.notifications.count, 1)
    }

    private func info(_ name: String) -> VideoInfo {
        VideoInfo(
            sourceURL: "https://example.com/\(name)", videoID: name, title: name,
            durationText: nil, thumbnailURL: nil, uploader: nil, formats: [], subtitles: []
        )
    }

    private func request(_ name: String) -> DownloadRequest {
        DownloadRequest(
            url: "https://example.com/\(name)", videoID: name, formatID: "best",
            subtitleLangs: [], autoSubtitleLangs: [],
            destinationDirectory: FileManager.default.temporaryDirectory
        )
    }
}

@MainActor
private final class CompletionRecorder: QueueCompletionNotifying {
    var notifications: [QueueCompletionNotification] = []
    var onNotify: (() -> Void)?
    var publishedAtNotify: Int?

    func queueDidComplete(_ notification: QueueCompletionNotification) {
        notifications.append(notification)
        onNotify?()
    }
}

private struct UnusedEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo {
        throw MoongateError.analyzeFailed("not used")
    }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        XCTFail("No task in this test starts")
        throw MoongateError.downloadFailed("not used")
    }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}
