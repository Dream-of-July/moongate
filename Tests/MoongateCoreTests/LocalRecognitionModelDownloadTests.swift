import XCTest
@testable import Moongate
@testable import MoongateCore

/// The download of recognition files belongs to the app, not to the Settings window.
@MainActor
final class LocalRecognitionModelDownloadTests: XCTestCase {
    private let request = LocalRecognitionModelDownload.Request(
        capabilityRequest: .queuedTask(UUID()),
        targetMode: .automatic
    )

    func testClosingSettingsLetsTheDownloadFinishAndApplyItsResult() async throws {
        let download = LocalRecognitionModelDownload()
        let server = FakeInstall()
        var applied: [(LocalRecognitionModelDownload.Outcome, LocalRecognitionModelDownload.Request)] = []
        download.attach()
        download.start(modelID: "model-a", request: request, install: server.install) { applied.append(($0, $1)) }
        await server.waitUntilStarted()

        // The Settings window closes mid-download.
        download.detach()
        XCTAssertTrue(download.isRunning, "closing Settings must not stop the download")
        XCTAssertFalse(server.wasCancelled)

        server.finish(installedPath: "/models/model-a.bin")
        try await waitUntil { download.phase == .idle }

        XCTAssertEqual(applied.count, 1)
        XCTAssertEqual(applied.first?.0, .init(modelID: "model-a", installedPath: "/models/model-a.bin"))
        XCTAssertEqual(applied.first?.1, request, "the result goes to what the download was started for")
        XCTAssertNil(download.request)
    }

    func testReopenedSettingsSeesProgressAndReceivesTheResult() async throws {
        let download = LocalRecognitionModelDownload()
        let server = FakeInstall()
        var applied = 0
        download.attach()
        download.start(modelID: "model-a", request: request, install: server.install) { _, _ in applied += 1 }
        await server.waitUntilStarted()
        download.detach()

        server.report(fraction: 0.4)
        try await waitUntil { download.phase == .downloading(progress: 0.4) }

        // Settings opens again: same download, same request, and the result is handed to it.
        download.attach()
        XCTAssertEqual(download.request, request)
        server.finish(installedPath: "/models/model-a.bin")
        try await waitUntil { download.phase != .downloading(progress: 0.4) }

        XCTAssertEqual(download.phase, .finished(.init(modelID: "model-a", installedPath: "/models/model-a.bin")))
        XCTAssertEqual(applied, 0, "an open Settings window applies the result itself")
        download.acknowledge()
        XCTAssertEqual(download.phase, .idle)
    }

    func testCancelStopsTheDownloadAndAppliesNothing() async throws {
        let download = LocalRecognitionModelDownload()
        let server = FakeInstall()
        var applied = 0
        download.start(modelID: "model-a", request: request, install: server.install) { _, _ in applied += 1 }
        await server.waitUntilStarted()

        download.cancel()
        XCTAssertEqual(download.phase, .cancelling)
        try await waitUntil { download.phase == .idle }

        XCTAssertTrue(server.wasCancelled, "the explicit Cancel still cancels")
        XCTAssertEqual(applied, 0)
        XCTAssertFalse(download.isRunning)
    }

    func testFailureIsShownUntilAcknowledgedAndASecondStartIsIgnoredWhileRunning() async throws {
        let download = LocalRecognitionModelDownload()
        let server = FakeInstall()
        let second = FakeInstall()
        download.start(modelID: "model-a", request: request, install: server.install) { _, _ in }
        download.start(modelID: "model-b", request: request, install: second.install) { _, _ in }
        await server.waitUntilStarted()
        XCTAssertFalse(second.hasStarted, "one download at a time")

        server.fail()
        try await waitUntil { download.phase == .failed }

        XCTAssertEqual(download.request, request, "kept for Retry")
        download.acknowledge()
        XCTAssertEqual(download.phase, .idle)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("condition not reached in time")
    }
}

/// Stands in for the installer: the test decides when it reports progress and how it ends.
private final class FakeInstall: @unchecked Sendable {
    private enum Ending {
        case finished(String)
        case failed
    }

    private struct Failed: Error {}

    private let lock = NSLock()
    private var started = false
    private var cancelled = false
    private var progress: (@Sendable (ASRProgress) -> Void)?
    private var ending: Ending?

    var hasStarted: Bool { lock.withLock { started } }
    var wasCancelled: Bool { lock.withLock { cancelled } }

    var install: LocalRecognitionModelDownload.Install {
        { [self] modelID, progress in
            lock.withLock {
                started = true
                self.progress = progress
            }
            while true {
                if Task.isCancelled {
                    lock.withLock { cancelled = true }
                    throw CancellationError()
                }
                switch lock.withLock({ ending }) {
                case .finished(let path)?:
                    return ASRModelStatus(
                        modelID: modelID,
                        state: .installed,
                        installedURL: URL(fileURLWithPath: path),
                        expectedSha256: "",
                        sizeBytes: 1
                    )
                case .failed?:
                    throw Failed()
                case nil:
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
            }
        }
    }

    func waitUntilStarted() async {
        while !hasStarted { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func report(fraction: Double) {
        let progress = lock.withLock { self.progress }
        progress?(ASRProgress(phase: .modelDownload, completedUnits: fraction, totalUnits: 1))
    }

    func finish(installedPath: String) {
        lock.withLock { ending = .finished(installedPath) }
    }

    func fail() {
        lock.withLock { ending = .failed }
    }
}
