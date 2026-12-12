#if !os(Windows)
import XCTest
@testable import MoongateCore

/// What the run-once yt-dlp / ffprobe calls (`-J`, the subtitle probe, ffprobe on a URL) have
/// always done, pinned with /bin/sh stand-ins: the whole stdout and stderr, the subprocess
/// PATH, an empty stdin, SIGTERM then a 3 s SIGKILL of the whole tree on timeout or cancel,
/// a 10 s wait for the pipes, and the errors each ending maps to.
final class CollectingProcessContractTests: XCTestCase {
    /// The implementation under test.
    func runCollecting(
        executable: String,
        arguments: [String],
        timeout: TimeInterval?
    ) async throws -> (status: Int32, stdout: Data, stderr: Data, timedOut: Bool) {
        // The options the `-J`, subtitle-probe and URL ffprobe call sites pass to `ProcessRunner`.
        let output = try await YtDlpEngine.runCollecting(
            ProcessSpec(
                executable: URL(fileURLWithPath: executable),
                arguments: arguments,
                environment: YtDlpEngine.subprocessEnvironment()
            ),
            options: ProcessRunOptions(
                lineStreams: [],
                collectStdout: true,
                stderrTailBytes: .max,
                timeout: timeout,
                stopPolicy: .terminateThenKill(grace: 3, scope: .tree),
                eofGrace: 10
            )
        )
        return (output.status, output.stdout, output.stderr, output.timedOut)
    }

    private func sh(_ script: String, timeout: TimeInterval? = nil) async throws -> (status: Int32, stdout: Data, stderr: Data, timedOut: Bool) {
        try await runCollecting(executable: "/bin/sh", arguments: ["-c", script], timeout: timeout)
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    private func waitUntilGone(_ pid: Int32, limit: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return kill(pid, 0) != 0
    }

    private func assertCancelled<T>(_ result: Result<T, Error>, file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let error) = result, case MoongateError.cancelled = error else {
            return XCTFail("expected MoongateError.cancelled, got \(result)", file: file, line: line)
        }
    }

    /// Starts `script`, waits until it wrote `marker` to `file`, then cancels the task.
    private func cancelOnceStarted(_ script: String, marker: URL) async throws -> (Result<(status: Int32, stdout: Data, stderr: Data, timedOut: Bool), Error>, TimeInterval) {
        let task = Task { try await self.sh(script) }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let start = Date()
        task.cancel()
        let result = await task.result
        return (result, Date().timeIntervalSince(start))
    }

    private func marker() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("collect-\(UUID().uuidString)")
    }

    // MARK: - Output

    func testCollectsTheWholeStdoutAndStderr() async throws {
        let result = try await sh(
            "echo '{\"a\":1}'; i=0; while [ $i -lt 700 ]; do printf '%063d\\n' $i >&2; i=$((i+1)); done; exit 4"
        )
        XCTAssertEqual(result.status, 4)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(text(result.stdout), "{\"a\":1}\n")
        XCTAssertEqual(result.stderr.count, 700 * 64)
    }

    func testUsesTheSubprocessEnvironmentAndAnEmptyStdin() async throws {
        let result = try await sh("echo \"$PATH\"; cat; echo end")
        XCTAssertEqual(text(result.stdout), "\(YtDlpEngine.subprocessEnvironment()["PATH"] ?? "")\nend\n")
    }

    func testLaunchFailureThrowsAnalyzeFailedNamingTheProgram() async {
        do {
            _ = try await runCollecting(executable: "/nonexistent/moongate-tool", arguments: [], timeout: 5)
            XCTFail("a missing executable must throw")
        } catch MoongateError.analyzeFailed(let message) {
            let prefix = "\(CoreL10n.text(en: "Could not start", zhHans: "无法启动", zhHant: "無法啟動")) moongate-tool："
            XCTAssertTrue(message.hasPrefix(prefix), message)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: - Timeout

    func testTimeoutSendsSIGTERM() async throws {
        let start = Date()
        let result = try await sh("trap 'echo got-term; exit 7' TERM; while :; do sleep 0.05; done", timeout: 0.3)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.status, 7)
        XCTAssertEqual(text(result.stdout), "got-term\n")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
    }

    func testTimeoutKillsTheWholeTreeThreeSecondsLater() async throws {
        let start = Date()
        let result = try await sh("trap '' TERM; sleep 30 & echo $!; while :; do sleep 0.05; done", timeout: 0.3)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.status, SIGKILL)
        XCTAssertGreaterThanOrEqual(elapsed, 3)
        XCTAssertLessThan(elapsed, 8)
        let child = try XCTUnwrap(Int32(text(result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)))
        let gone = await waitUntilGone(child)
        XCTAssertTrue(gone, "the background child is part of the tree")
    }

    // MARK: - Cancel

    func testCancelSendsSIGTERMAndThrowsCancelled() async throws {
        let started = marker()
        defer { try? FileManager.default.removeItem(at: started) }
        let (result, elapsed) = try await cancelOnceStarted(
            "trap 'exit 3' TERM; touch '\(started.path)'; while :; do sleep 0.05; done",
            marker: started
        )
        assertCancelled(result)
        XCTAssertLessThan(elapsed, 2.5)
    }

    func testCancelKillsTheWholeTreeThreeSecondsLater() async throws {
        let started = marker()
        let childFile = marker()
        defer {
            try? FileManager.default.removeItem(at: started)
            try? FileManager.default.removeItem(at: childFile)
        }
        let (result, elapsed) = try await cancelOnceStarted(
            "trap '' TERM; sleep 30 & echo $! > '\(childFile.path)'; touch '\(started.path)'; while :; do sleep 0.05; done",
            marker: started
        )
        assertCancelled(result)
        XCTAssertGreaterThanOrEqual(elapsed, 2.8)
        XCTAssertLessThan(elapsed, 8)
        let child = try XCTUnwrap(Int32(try String(contentsOf: childFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let gone = await waitUntilGone(child)
        XCTAssertTrue(gone)
    }

    // MARK: - Pipes

    func testReturnsTenSecondsAfterExitWhenAGrandchildKeepsThePipeOpen() async throws {
        let start = Date()
        let result = try await sh("sleep 60 & echo $!; exit 0", timeout: 30)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.status, 0)
        XCTAssertFalse(result.timedOut)
        XCTAssertGreaterThanOrEqual(elapsed, 9.5)
        XCTAssertLessThan(elapsed, 14)
        if let pid = Int32(text(result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)) { kill(pid, SIGKILL) }
    }
}
#endif
