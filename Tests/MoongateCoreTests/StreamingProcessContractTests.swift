#if !os(Windows)
import XCTest
@testable import MoongateCore

/// What the ffmpeg and yt-dlp streaming runs have always done, pinned with /bin/sh stand-ins:
/// stdout lines, a 16 KB stderr tail, the subprocess PATH, SIGINT then a 3 s kill of the
/// direct children and the process on cancel, an immediate kill on a stall that pausing
/// suspends, a 5 s wait for the pipes, and the errors each ending maps to.
final class StreamingProcessContractTests: XCTestCase {
    struct Call {
        var executable = "/bin/sh"
        /// The name the launch-failure sentence uses.
        var program = "yt-dlp"
        var arguments: [String]
        var currentDirectory: URL?
        var stallTimeout: TimeInterval?
        var isSuspended: (@Sendable () -> Bool)?
        var onStart: (@Sendable (Int32) -> Void)?
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ line: String) { lock.lock(); items.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    final class PIDs: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Int32] = []
        func append(_ pid: Int32) { lock.lock(); items.append(pid); lock.unlock() }
        var all: [Int32] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// The options every ffmpeg and yt-dlp streaming call site passes to `ProcessRunner`.
    func runStreaming(
        _ call: Call,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> (status: Int32, stderrTail: String) {
        try await YtDlpEngine.runStreaming(
            ProcessSpec(
                executable: URL(fileURLWithPath: call.executable),
                arguments: call.arguments,
                environment: YtDlpEngine.subprocessEnvironment(),
                currentDirectory: call.currentDirectory
            ),
            program: call.program,
            options: ProcessRunOptions(
                lineStreams: [.stdout],
                stderrTailBytes: 16 * 1024,
                stallTimeout: call.stallTimeout,
                isSuspended: call.isSuspended,
                stopPolicy: .interruptThenKill(grace: 3, scope: .directChildren),
                stallStopPolicy: .kill(scope: .directChildren),
                trimsUnterminatedLastLine: true,
                eofGrace: 5,
                onStart: call.onStart
            ),
            onLine: onLine
        )
    }

    private func sh(_ script: String) -> Call { Call(arguments: ["-c", script]) }

    private func cancelAfter(
        _ call: Call,
        firstLine: String,
        lines: Lines
    ) async throws -> (Result<(status: Int32, stderrTail: String), Error>, TimeInterval) {
        let task = Task { try await self.runStreaming(call) { lines.append($0) } }
        let deadline = Date().addingTimeInterval(5)
        while !lines.all.contains(firstLine), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let start = Date()
        task.cancel()
        let result = await task.result
        return (result, Date().timeIntervalSince(start))
    }

    private func assertCancelled(_ result: Result<(status: Int32, stderrTail: String), Error>, file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let error) = result, case MoongateError.cancelled = error else {
            return XCTFail("expected MoongateError.cancelled, got \(result)", file: file, line: line)
        }
    }

    private func waitUntilGone(_ pid: Int32, limit: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return kill(pid, 0) != 0
    }

    // MARK: - Output

    func testStreamsStdoutLinesAndKeepsStderrOutOfThem() async throws {
        let lines = Lines()
        let result = try await runStreaming(sh("printf 'one\\r\\n\\ntwo\\n'; echo err >&2; printf '  last  '; exit 3")) {
            lines.append($0)
        }
        XCTAssertEqual(result.status, 3)
        XCTAssertEqual(lines.all, ["one", "two", "last"])
        XCTAssertEqual(result.stderrTail, "err\n")
    }

    func testKeepsTheLast16KBOfStderr() async throws {
        let result = try await runStreaming(
            sh("i=0; while [ $i -lt 700 ]; do printf '%063d\\n' $i >&2; i=$((i+1)); done")
        ) { _ in }
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stderrTail.utf8.count, 16 * 1024)
        XCTAssertTrue(result.stderrTail.hasSuffix(String(format: "%063d\n", 699)))
    }

    func testUsesTheSubprocessEnvironmentWorkingDirectoryAndAnEmptyStdin() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var call = sh("echo \"$PATH\"; pwd -P; cat; echo end")
        call.currentDirectory = folder
        let lines = Lines()
        let result = try await runStreaming(call) { lines.append($0) }
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(lines.all, [
            YtDlpEngine.subprocessEnvironment()["PATH"] ?? "",
            realpath(folder.path, nil).map { pointer in
                defer { free(pointer) }
                return String(cString: pointer)
            } ?? folder.path,
            "end",
        ])
    }

    func testOnStartGetsThePid() async throws {
        let pids = PIDs()
        let lines = Lines()
        var call = sh("echo $$")
        call.onStart = { pids.append($0) }
        _ = try await runStreaming(call) { lines.append($0) }
        XCTAssertEqual(pids.all.map(String.init), lines.all)
    }

    func testTheYtDlpLaunchSentenceIsUnchanged() async {
        do {
            _ = try await runStreaming(Call(executable: "/nonexistent/moongate-tool", arguments: [])) { _ in }
            XCTFail("a missing executable must throw")
        } catch MoongateError.downloadFailed(let message) {
            let prefix = CoreL10n.text(en: "Could not start yt-dlp：", zhHans: "无法启动 yt-dlp：", zhHant: "無法啟動 yt-dlp：")
            XCTAssertTrue(message.hasPrefix(prefix), message)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testLaunchFailureNamesTheProgramThatFailed() async {
        for program in ["ffmpeg", "ffprobe"] {
            do {
                _ = try await runStreaming(Call(executable: "/nonexistent/moongate-tool", program: program, arguments: [])) { _ in }
                XCTFail("a missing executable must throw")
            } catch MoongateError.downloadFailed(let message) {
                let prefix = "\(CoreL10n.text(en: "Could not start", zhHans: "无法启动", zhHant: "無法啟動")) \(program)："
                XCTAssertTrue(message.hasPrefix(prefix), message)
                XCTAssertFalse(message.contains("yt-dlp"), message)
            } catch {
                XCTFail("unexpected \(error)")
            }
        }
    }

    // MARK: - Cancel

    func testCancelSendsSIGINTAndThrowsCancelled() async throws {
        let lines = Lines()
        let (result, elapsed) = try await cancelAfter(
            sh("trap 'echo got-int; exit 3' INT; echo ready; while :; do sleep 0.05; done"),
            firstLine: "ready",
            lines: lines
        )
        assertCancelled(result)
        XCTAssertTrue(lines.all.contains("got-int"))
        XCTAssertLessThan(elapsed, 2.5)
    }

    func testCancelKillsTheChildrenAndTheProcessThreeSecondsLater() async throws {
        let lines = Lines()
        let (result, elapsed) = try await cancelAfter(
            sh("trap '' INT; sleep 30 & echo $!; echo ready; while :; do sleep 0.05; done"),
            firstLine: "ready",
            lines: lines
        )
        assertCancelled(result)
        XCTAssertGreaterThanOrEqual(elapsed, 2.8)
        XCTAssertLessThan(elapsed, 7)
        let child = try XCTUnwrap(lines.all.first.flatMap { Int32($0) })
        let gone = await waitUntilGone(child)
        XCTAssertTrue(gone, "the direct child is killed with the process")
    }

    func testCancelBeforeLaunchSkipsOnStartAndThrowsCancelled() async throws {
        let pids = PIDs()
        var call = sh("trap 'exit 3' INT; while :; do sleep 0.05; done")
        call.onStart = { pids.append($0) }
        let task = Task { () -> (status: Int32, stderrTail: String) in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await self.runStreaming(call) { _ in }
        }
        assertCancelled(await task.result)
        XCTAssertEqual(pids.all, [])
    }

    // MARK: - Stall

    func testStallKillsAtOnceAndThrowsProcessStalledError() async throws {
        var call = sh("trap 'echo got-int' INT; echo ready; sleep 30")
        call.stallTimeout = 1
        let lines = Lines()
        let start = Date()
        do {
            _ = try await runStreaming(call) { lines.append($0) }
            XCTFail("a silent run must count as stalled")
        } catch is ProcessStalledError {
            // The first check runs after max(5, min(15, stall / 4)) seconds.
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertGreaterThanOrEqual(elapsed, 4.5)
            XCTAssertLessThan(elapsed, 9)
            XCTAssertEqual(lines.all, ["ready"], "a stall is a SIGKILL, not a SIGINT")
        }
    }

    func testAPausedRunIsNotTreatedAsStalled() async throws {
        var call = sh("sleep 6; echo done")
        call.stallTimeout = 1
        call.isSuspended = { true }
        let lines = Lines()
        let result = try await runStreaming(call) { lines.append($0) }
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(lines.all, ["done"])
    }

    // MARK: - Pipes

    func testReturnsFiveSecondsAfterExitWhenAGrandchildKeepsThePipeOpen() async throws {
        let lines = Lines()
        let start = Date()
        let result = try await runStreaming(sh("sleep 30 & echo $!; exit 0")) { lines.append($0) }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.status, 0)
        XCTAssertGreaterThanOrEqual(elapsed, 4.5)
        XCTAssertLessThan(elapsed, 9)
        if let pid = lines.all.first.flatMap({ Int32($0) }) { kill(pid, SIGKILL) }
    }
}
#endif
