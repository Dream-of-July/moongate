#if !os(Windows)
import XCTest
@testable import MoongateCore

/// Small /bin/sh scripts stand in for yt-dlp, ffmpeg and whisper.cpp.
final class ProcessRunnerTests: XCTestCase {
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(ProcessStream, String)] = []
        func append(_ stream: ProcessStream, _ line: String) {
            lock.lock(); items.append((stream, line)); lock.unlock()
        }
        func lines(_ stream: ProcessStream) -> [String] {
            lock.lock(); defer { lock.unlock() }
            return items.filter { $0.0 == stream }.map(\.1)
        }
    }

    private final class PIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int32?
        func set(_ pid: Int32) { lock.lock(); value = pid; lock.unlock() }
        var pid: Int32? { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func sh(_ script: String) -> ProcessSpec {
        ProcessSpec(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
    }

    private func run(
        _ script: String,
        _ options: ProcessRunOptions,
        lines: Lines = Lines()
    ) async throws -> (ProcessOutcome, TimeInterval) {
        let start = Date()
        let outcome = try await ProcessRunner().run(sh(script), options: options) { lines.append($0, $1) }
        return (outcome, Date().timeIntervalSince(start))
    }

    /// Waits until `pid` is gone (killed and reaped), at most `limit` seconds.
    private func waitUntilGone(_ pid: Int32, limit: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return kill(pid, 0) != 0
    }

    // MARK: - Exit, streaming, capture

    func testStreamsLinesAndKeepsTheStderrTail() async throws {
        let lines = Lines()
        let (outcome, _) = try await run(
            "printf 'one\\ntwo\\r\\n\\nthr'; printf 'ee\\n'; echo warn >&2; printf 'last' >&2; exit 2",
            ProcessRunOptions(lineStreams: [.stdout, .stderr], stopPolicy: .killTree),
            lines: lines
        )
        XCTAssertEqual(outcome.status, 2)
        XCTAssertFalse(outcome.signaled)
        XCTAssertEqual(outcome.endReason, .exited)
        XCTAssertEqual(lines.lines(.stdout), ["one", "two", "three"])
        XCTAssertEqual(lines.lines(.stderr), ["warn", "last"])
        XCTAssertEqual(outcome.stderrTail, "warn\nlast")
        XCTAssertNil(outcome.stdout)
        XCTAssertFalse(outcome.pipesLeftOpen)
    }

    func testTrimsOnlyAnUnterminatedLastLineWhenAsked() async throws {
        let script = "printf ' kept \\n  tail  '"
        let plain = Lines()
        _ = try await run(script, ProcessRunOptions(stopPolicy: .killTree), lines: plain)
        XCTAssertEqual(plain.lines(.stdout), [" kept ", "  tail  "])
        let trimmed = Lines()
        _ = try await run(script, ProcessRunOptions(stopPolicy: .killTree, trimsUnterminatedLastLine: true), lines: trimmed)
        XCTAssertEqual(trimmed.lines(.stdout), [" kept ", "tail"])
    }

    func testCollectsStdoutAndCapsTheStderrTail() async throws {
        let lines = Lines()
        let (outcome, _) = try await run(
            "echo '{\"a\":1}'; printf '0123456789' >&2",
            ProcessRunOptions(lineStreams: [], collectStdout: true, stderrTailBytes: 4, stopPolicy: .killTree),
            lines: lines
        )
        XCTAssertEqual(outcome.stdout.map { String(decoding: $0, as: UTF8.self) }, "{\"a\":1}\n")
        XCTAssertEqual(outcome.stderrTail, "6789")
        XCTAssertTrue(lines.lines(.stdout).isEmpty, "stdout was not asked for as lines")
    }

    func testPassesEnvironmentAndWorkingDirectoryAndReportsThePID() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProcessRunnerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = PIDBox()
        let lines = Lines()
        var spec = sh("echo \"$MOONGATE_TEST_VALUE\"; pwd -P; echo $$")
        spec.environment = ["MOONGATE_TEST_VALUE": "hello", "PATH": "/usr/bin:/bin"]
        spec.currentDirectory = directory
        let outcome = try await ProcessRunner().run(
            spec,
            options: ProcessRunOptions(stopPolicy: .killTree, onStart: { started.set($0) })
        ) { lines.append($0, $1) }
        XCTAssertEqual(outcome.endReason, .exited)
        let out = lines.lines(.stdout)
        XCTAssertEqual(out.first, "hello")
        XCTAssertEqual(
            out.dropFirst().first.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
            directory.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(out.last.flatMap { Int32($0) }, started.pid)
    }

    func testLaunchFailureThrows() async {
        do {
            _ = try await ProcessRunner().run(
                ProcessSpec(executable: URL(fileURLWithPath: "/nonexistent/moongate-tool")),
                options: ProcessRunOptions(stopPolicy: .killTree)
            )
            XCTFail("expected a launch error")
        } catch let error as ProcessLaunchError {
            XCTAssertEqual(error.executable, "moongate-tool")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: - Watchdogs

    func testQuietHangIsStoppedAsStalled() async throws {
        let (outcome, elapsed) = try await run(
            "echo started; exec sleep 30",
            ProcessRunOptions(stallTimeout: 0.4, stallCheckInterval: 0.1, stopPolicy: .killTree)
        )
        XCTAssertEqual(outcome.endReason, .stalled)
        XCTAssertTrue(outcome.signaled)
        XCTAssertEqual(outcome.status, SIGKILL)
        XCTAssertLessThan(elapsed, 5)
    }

    func testSteadyOutputIsNotAStallButTheTimeoutStillApplies() async throws {
        let lines = Lines()
        let (outcome, elapsed) = try await run(
            "while :; do echo tick; sleep 0.05; done",
            ProcessRunOptions(timeout: 3.0, stallTimeout: 1.5, stallCheckInterval: 0.1,
                              stopPolicy: .terminateThenKill(grace: 1, scope: .tree)),
            lines: lines
        )
        XCTAssertEqual(outcome.endReason, .timedOut)
        XCTAssertGreaterThan(lines.lines(.stdout).count, 5)
        XCTAssertGreaterThanOrEqual(elapsed, 2.9)
        XCTAssertLessThan(elapsed, 8)
    }

    func testTimeoutStopsAHang() async throws {
        let (outcome, elapsed) = try await run(
            "exec sleep 30",
            ProcessRunOptions(timeout: 0.3, stopPolicy: .terminateThenKill(grace: 2, scope: .processOnly))
        )
        XCTAssertEqual(outcome.endReason, .timedOut)
        XCTAssertTrue(outcome.signaled)
        XCTAssertEqual(outcome.status, SIGTERM)
        XCTAssertLessThan(elapsed, 5)
    }

    /// A timer that fires between the real exit and the end of the run must not turn a
    /// clean exit into a timeout. Timeouts are spread around the exit time so many runs
    /// land in that window (before the fix about 1 in 5 did at 60 ms).
    func testTimerFiringJustAfterACleanExitIsNotATimeout() async throws {
        let spec = ProcessSpec(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["0.02"])
        var outcomes: [(TimeInterval, ProcessOutcome)] = []
        for index in 0..<80 {
            let timeout = 0.02 + Double(index % 4) * 0.005
            let options = ProcessRunOptions(timeout: timeout, stopPolicy: .terminateThenKill(grace: 2, scope: .processOnly))
            outcomes.append((timeout, try await ProcessRunner().run(spec, options: options)))
        }
        for (timeout, outcome) in outcomes {
            if outcome.endReason == .timedOut {
                XCTAssertTrue(outcome.signaled, "timeout \(timeout): reported as timed out but the process exited \(outcome.status) on its own")
            } else {
                XCTAssertEqual(outcome.endReason, .exited, "timeout \(timeout)")
                XCTAssertFalse(outcome.signaled)
                XCTAssertEqual(outcome.status, 0)
            }
        }
    }

    func testSuspendedProcessIsNotKilledByTheStallWatchdog() async throws {
        let lines = Lines()
        let (outcome, _) = try await run(
            "sleep 1.2; echo done",
            ProcessRunOptions(stallTimeout: 0.3, stallCheckInterval: 0.1, isSuspended: { true }, stopPolicy: .killTree),
            lines: lines
        )
        XCTAssertEqual(outcome.endReason, .exited)
        XCTAssertEqual(outcome.status, 0)
        XCTAssertEqual(lines.lines(.stdout), ["done"])
    }

    // MARK: - Stall clock

    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 1_000
        var now: TimeInterval { lock.lock(); defer { lock.unlock() }; return value }
        func advance(_ seconds: TimeInterval) { lock.lock(); value += seconds; lock.unlock() }
    }

    /// Lid closed: wall time passes, the awake clock does not. A process that was
    /// asleep with the Mac is not stuck, however long the sleep was.
    func testTimeTheMacSpentAsleepIsNotSilence() async throws {
        let clock = FakeClock()
        let lines = Lines()
        let (outcome, _) = try await run(
            // Far longer in wall time than the stall limit.
            "sleep 1.2; echo done",
            ProcessRunOptions(stallTimeout: 0.3, stallCheckInterval: 0.1, stopPolicy: .killTree,
                              stallClock: { clock.now }),
            lines: lines
        )
        XCTAssertEqual(outcome.endReason, .exited)
        XCTAssertEqual(outcome.status, 0)
        XCTAssertEqual(lines.lines(.stdout), ["done"])
    }

    func testSilenceOnTheStallClockStopsTheRun() async throws {
        let clock = FakeClock()
        let spec = ProcessSpec(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"])
        let started = Date()
        let outcome = try await ProcessRunner().run(
            spec,
            options: ProcessRunOptions(
                stallTimeout: 300, stallCheckInterval: 0.1, stopPolicy: .killTree,
                onStart: { _ in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { clock.advance(301) }
                },
                stallClock: { clock.now }
            )
        )
        XCTAssertEqual(outcome.endReason, .stalled)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// The default clock is the one that stands still while the Mac sleeps (the
    /// one DispatchTime and the watchdog's timer use), not the wall clock.
    func testDefaultStallClockIsTheAwakeClock() {
        let before = TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        let value = ProcessRunOptions.awakeSeconds()
        let after = TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        XCTAssertGreaterThanOrEqual(value, before)
        XCTAssertLessThanOrEqual(value, after)
        XCTAssertNil(ProcessRunOptions(stopPolicy: .killTree).stallClock)
    }

    func testGrandchildHoldingThePipeCannotHoldTheRun() async throws {
        let lines = Lines()
        let (outcome, elapsed) = try await run(
            // The background sleep inherits stdout and keeps it open after sh exits.
            "sleep 30 & echo $!; exit 0",
            ProcessRunOptions(stopPolicy: .killTree, eofGrace: 0.5),
            lines: lines
        )
        XCTAssertEqual(outcome.endReason, .exited)
        XCTAssertEqual(outcome.status, 0)
        XCTAssertTrue(outcome.pipesLeftOpen)
        XCTAssertLessThan(elapsed, 5)
        if let pid = lines.lines(.stdout).first.flatMap({ Int32($0) }) { kill(pid, SIGKILL) }
    }

    // MARK: - Stop policies

    private func cancelAfterStart(
        _ script: String,
        policy: ProcessStopPolicy,
        lines: Lines,
        firstLine: String
    ) async throws -> ProcessOutcome {
        let task = Task {
            try await ProcessRunner().run(self.sh(script), options: ProcessRunOptions(stopPolicy: policy, eofGrace: 0.5)) {
                lines.append($0, $1)
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while !lines.lines(.stdout).contains(where: { $0.hasPrefix(firstLine) }), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        task.cancel()
        return try await task.value
    }

    func testInterruptPolicySendsSIGINT() async throws {
        let lines = Lines()
        let outcome = try await cancelAfterStart(
            "trap 'echo got-int; exit 3' INT; echo ready; while :; do sleep 0.05; done",
            policy: .interruptThenKill(grace: 3, scope: .tree),
            lines: lines,
            firstLine: "ready"
        )
        XCTAssertEqual(outcome.endReason, .cancelled)
        XCTAssertEqual(outcome.status, 3)
        XCTAssertFalse(outcome.signaled)
        XCTAssertTrue(lines.lines(.stdout).contains("got-int"))
    }

    func testTerminatePolicySendsSIGTERM() async throws {
        let lines = Lines()
        let outcome = try await cancelAfterStart(
            "trap 'echo got-term; exit 4' TERM; echo ready; while :; do sleep 0.05; done",
            policy: .terminateThenKill(grace: 3, scope: .tree),
            lines: lines,
            firstLine: "ready"
        )
        XCTAssertEqual(outcome.endReason, .cancelled)
        XCTAssertEqual(outcome.status, 4)
        XCTAssertTrue(lines.lines(.stdout).contains("got-term"))
    }

    func testGracefulPolicyEscalatesToSIGKILLWhenIgnored() async throws {
        let lines = Lines()
        let start = Date()
        let outcome = try await cancelAfterStart(
            "trap '' TERM; echo ready; while :; do sleep 0.05; done",
            policy: .terminateThenKill(grace: 0.3, scope: .tree),
            lines: lines,
            firstLine: "ready"
        )
        XCTAssertEqual(outcome.endReason, .cancelled)
        XCTAssertTrue(outcome.signaled)
        XCTAssertEqual(outcome.status, SIGKILL)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testKillTreePolicyKillsChildrenToo() async throws {
        let lines = Lines()
        let outcome = try await cancelAfterStart(
            "sleep 30 & echo child $!; wait",
            policy: .killTree,
            lines: lines,
            firstLine: "child"
        )
        XCTAssertEqual(outcome.endReason, .cancelled)
        XCTAssertTrue(outcome.signaled)
        let child = try XCTUnwrap(lines.lines(.stdout).first.flatMap { Int32($0.dropFirst(6)) })
        let gone = await waitUntilGone(child)
        if !gone { kill(child, SIGKILL) }
        XCTAssertTrue(gone, "the child must die with its parent")
    }

    func testProcessOnlyScopeLeavesChildrenAlone() async throws {
        let lines = Lines()
        let outcome = try await cancelAfterStart(
            "trap '' TERM; sleep 30 & echo child $!; while :; do sleep 0.05; done",
            policy: .terminateThenKill(grace: 0.2, scope: .processOnly),
            lines: lines,
            firstLine: "child"
        )
        XCTAssertEqual(outcome.endReason, .cancelled)
        let child = try XCTUnwrap(lines.lines(.stdout).first.flatMap { Int32($0.dropFirst(6)) })
        XCTAssertEqual(kill(child, 0), 0, "process-only scope must not reach the child")
        kill(child, SIGKILL)
    }

    func testStallUsesItsOwnStopPolicy() async throws {
        let lines = Lines()
        let (outcome, elapsed) = try await run(
            "trap 'echo got-int' INT; echo ready; sleep 30",
            ProcessRunOptions(
                stallTimeout: 0.4,
                stallCheckInterval: 0.1,
                stopPolicy: .interruptThenKill(grace: 3, scope: .directChildren),
                stallStopPolicy: .kill(scope: .directChildren),
                eofGrace: 0.5
            ),
            lines: lines
        )
        XCTAssertEqual(outcome.endReason, .stalled)
        XCTAssertTrue(outcome.signaled)
        XCTAssertEqual(outcome.status, SIGKILL)
        XCTAssertEqual(lines.lines(.stdout), ["ready"], "no SIGINT on a stall")
        XCTAssertLessThan(elapsed, 2.5)
    }

    func testFirstStopReasonWins() async throws {
        let task = Task {
            try await ProcessRunner().run(
                self.sh("exec sleep 30"),
                options: ProcessRunOptions(timeout: 0.2, stopPolicy: .terminateThenKill(grace: 2, scope: .tree))
            )
        }
        try await Task.sleep(nanoseconds: 600_000_000)
        task.cancel()
        let outcome = try await task.value
        XCTAssertEqual(outcome.endReason, .timedOut)
    }
}
#endif
