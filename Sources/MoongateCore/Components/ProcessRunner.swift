#if !os(Windows)
import Foundation

/// What to launch.
public struct ProcessSpec: Sendable, Equatable {
    public var executable: URL
    public var arguments: [String]
    /// nil inherits the app's environment.
    public var environment: [String: String]?
    /// nil keeps the app's working directory.
    public var currentDirectory: URL?

    public init(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
    }
}

public enum ProcessStream: Sendable, Hashable {
    case stdout
    case stderr
}

/// Which processes the final SIGKILL reaches.
public enum ProcessKillScope: Sendable, Equatable {
    /// The launched process only.
    case processOnly
    /// Its direct children, then the process (what the streaming runner does today).
    case directChildren
    /// Every descendant, then the process.
    case tree
}

/// How a run is stopped on cancel, timeout or stall. Each call site states the
/// policy it has today, so moving it onto this runner changes no signal.
public enum ProcessStopPolicy: Sendable, Equatable {
    /// SIGINT to the process, then SIGKILL to `scope` after `grace` seconds.
    case interruptThenKill(grace: TimeInterval, scope: ProcessKillScope)
    /// SIGTERM to the process, then SIGKILL to `scope` after `grace` seconds.
    case terminateThenKill(grace: TimeInterval, scope: ProcessKillScope)
    /// SIGKILL to the whole tree at once.
    case killTree
    /// SIGKILL to `scope` at once (the streaming runner's stall kill: direct children, then the process).
    case kill(scope: ProcessKillScope)
}

public struct ProcessRunOptions: Sendable {
    /// Streams delivered line by line through `onLine`. Empty lines are skipped.
    public var lineStreams: Set<ProcessStream>
    /// Keep the whole stdout in `ProcessOutcome.stdout`.
    public var collectStdout: Bool
    /// How much of the end of stderr to keep.
    public var stderrTailBytes: Int
    /// Absolute limit in seconds from launch. nil: none.
    public var timeout: TimeInterval?
    /// Seconds without any output on stdout or stderr before the run counts as
    /// stalled. nil: no watchdog.
    public var stallTimeout: TimeInterval?
    /// How often the watchdog looks. nil: `stallTimeout / 4`, kept within 5…15 s,
    /// the interval the streaming runner uses today.
    public var stallCheckInterval: TimeInterval?
    /// While this returns true (the task is paused with SIGSTOP) the stall
    /// clock does not run.
    public var isSuspended: (@Sendable () -> Bool)?
    /// A second sign of life next to stdout and stderr, read on every watchdog look:
    /// a number that changes while the process still works, such as the size of the
    /// file it writes. A change restarts the stall clock. nil: output only.
    public var stallProgressProbe: (@Sendable () -> Int64?)?
    public var stopPolicy: ProcessStopPolicy
    /// How a stall is stopped, when it differs from `stopPolicy`. nil: `stopPolicy`.
    public var stallStopPolicy: ProcessStopPolicy?
    /// Trim spaces and newlines from a streamed pipe's last line when it has no line
    /// break, as the old streaming runner did. Other lines only lose a trailing CR.
    public var trimsUnterminatedLastLine: Bool
    /// After the process exits, how long to wait for both pipes to reach EOF.
    /// A grandchild that keeps a pipe open cannot hold the run longer than this.
    public var eofGrace: TimeInterval
    /// Called with the pid right after launch, for example to register it for pausing.
    public var onStart: (@Sendable (Int32) -> Void)?
    /// The clock the stall watchdog measures silence on, in seconds. nil:
    /// `awakeSeconds`. Tests inject their own.
    public var stallClock: (@Sendable () -> TimeInterval)?

    /// Seconds this Mac has been awake since boot. It stands still during system
    /// sleep, like the watchdog's timer, so time spent asleep is not counted as
    /// silence: a wall clock would make the first look after a long sleep see the
    /// whole sleep as a stall and stop a healthy process.
    public static func awakeSeconds() -> TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    public init(
        lineStreams: Set<ProcessStream> = [.stdout],
        collectStdout: Bool = false,
        stderrTailBytes: Int = 16 * 1024,
        timeout: TimeInterval? = nil,
        stallTimeout: TimeInterval? = nil,
        stallCheckInterval: TimeInterval? = nil,
        isSuspended: (@Sendable () -> Bool)? = nil,
        stallProgressProbe: (@Sendable () -> Int64?)? = nil,
        stopPolicy: ProcessStopPolicy,
        stallStopPolicy: ProcessStopPolicy? = nil,
        trimsUnterminatedLastLine: Bool = false,
        eofGrace: TimeInterval = 5,
        onStart: (@Sendable (Int32) -> Void)? = nil,
        stallClock: (@Sendable () -> TimeInterval)? = nil
    ) {
        self.lineStreams = lineStreams
        self.collectStdout = collectStdout
        self.stderrTailBytes = stderrTailBytes
        self.timeout = timeout
        self.stallTimeout = stallTimeout
        self.stallCheckInterval = stallCheckInterval
        self.isSuspended = isSuspended
        self.stallProgressProbe = stallProgressProbe
        self.stopPolicy = stopPolicy
        self.stallStopPolicy = stallStopPolicy
        self.trimsUnterminatedLastLine = trimsUnterminatedLastLine
        self.eofGrace = eofGrace
        self.onStart = onStart
        self.stallClock = stallClock
    }
}

/// Why the run ended. The runner never turns this into an error: each caller
/// keeps mapping it to its own error and wording.
public enum ProcessEndReason: Sendable, Equatable {
    case exited
    case timedOut
    case stalled
    case cancelled
}

public struct ProcessOutcome: Sendable, Equatable {
    /// Exit code, or the signal number when `signaled`.
    public var status: Int32
    public var signaled: Bool
    public var endReason: ProcessEndReason
    /// The whole stdout when `collectStdout` was set.
    public var stdout: Data?
    public var stderrTail: String
    /// True when a pipe was still open `eofGrace` seconds after the exit.
    public var pipesLeftOpen: Bool
}

/// The executable could not be started.
public struct ProcessLaunchError: Error, Sendable {
    public let executable: String
    public let underlying: String
    /// The error `Process.run()` threw, for callers that report it as before.
    public let cause: any Error

    public init(executable: String, underlying: String, cause: any Error) {
        self.executable = executable
        self.underlying = underlying
        self.cause = cause
    }
}

public protocol ProcessRunning: Sendable {
    /// Runs to the end. Throws only when the process cannot be launched;
    /// cancellation, timeout and stall are reported in `endReason`.
    /// `onLine` may be called from two queues at once (stdout and stderr).
    func run(
        _ spec: ProcessSpec,
        options: ProcessRunOptions,
        onLine: @escaping @Sendable (ProcessStream, String) -> Void
    ) async throws -> ProcessOutcome
}

/// The one subprocess runner: line streaming, a stderr tail, an absolute
/// timeout, a stall watchdog that respects pausing, a bounded wait for EOF and
/// an explicit stop policy. stdin is always /dev/null.
public struct ProcessRunner: ProcessRunning {
    public init() {}

    public func run(
        _ spec: ProcessSpec,
        options: ProcessRunOptions,
        onLine: @escaping @Sendable (ProcessStream, String) -> Void = { _, _ in }
    ) async throws -> ProcessOutcome {
        let state = ProcessRunState(options: options)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessOutcome, Error>) in
                state.start(spec, onLine: onLine, continuation: continuation)
            }
        } onCancel: {
            state.stop(.cancelled)
        }
    }
}

private final class ProcessRunState: @unchecked Sendable {
    private let options: ProcessRunOptions
    private let lock = NSLock()
    private var process: Process?
    private var endReason: ProcessEndReason?
    /// Set once the stop policy signalled a process that was not already exiting.
    private var stopSignalSent = false
    /// The process was exiting right after the stop signal was sent.
    private var exitingAtSignal = false
    /// On `now()`'s clock, not the wall clock.
    private var lastActivity: TimeInterval = 0
    private var lastProbeValue: Int64?
    private var resumed = false
    private var buffers: [ProcessStream: Data] = [:]
    private var stdoutData = Data()
    private var stderrData = Data()
    private var timers: [DispatchSourceTimer] = []
    private var timersClosed = false

    init(options: ProcessRunOptions) {
        self.options = options
    }

    func start(
        _ spec: ProcessSpec,
        onLine: @escaping @Sendable (ProcessStream, String) -> Void,
        continuation: CheckedContinuation<ProcessOutcome, Error>
    ) {
        let process = Process()
        process.executableURL = spec.executable
        process.arguments = spec.arguments
        if let environment = spec.environment { process.environment = environment }
        if let directory = spec.currentDirectory { process.currentDirectoryURL = directory }
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let ioGroup = DispatchGroup()
        for (stream, pipe) in [(ProcessStream.stdout, outPipe), (.stderr, errPipe)] {
            ioGroup.enter()
            pipe.fileHandleForReading.readabilityHandler = { [self] handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    ioGroup.leave()
                    return
                }
                for line in consume(data, from: stream) { onLine(stream, line) }
            }
        }

        process.terminationHandler = { [self] finished in
            let status = finished.terminationStatus
            let signaled = finished.terminationReason == .uncaughtSignal
            DispatchQueue.global().async { [self] in
                cancelTimers()
                let drained = ioGroup.wait(timeout: .now() + max(0, options.eofGrace)) == .success
                for pipe in [outPipe, errPipe] {
                    pipe.fileHandleForReading.readabilityHandler = nil
                    // Release our end so a grandchild holding the pipe cannot keep the fd alive here.
                    if !drained { try? pipe.fileHandleForReading.close() }
                }
                for (stream, line) in flushRemainders() { onLine(stream, line) }
                finish(continuation) { [self] in
                    ProcessOutcome(
                        status: status,
                        signaled: signaled,
                        endReason: currentEndReason(signaled: signaled) ?? .exited,
                        stdout: options.collectStdout ? collectedStdout : nil,
                        stderrTail: stderrTail,
                        pipesLeftOpen: !drained
                    )
                }
            }
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            finish(continuation) {
                throw ProcessLaunchError(
                    executable: spec.executable.lastPathComponent,
                    underlying: error.localizedDescription,
                    cause: error
                )
            }
            return
        }

        let cancelledBeforeStart = register(process)
        options.onStart?(process.processIdentifier)
        if let reason = cancelledBeforeStart {
            applyStopPolicy(for: reason)
            return
        }
        scheduleWatchdogs()
    }

    // MARK: - Stopping

    /// The first reason wins; later ones (a cancel after a timeout) change nothing.
    func stop(_ reason: ProcessEndReason) {
        lock.lock()
        guard endReason == nil else {
            lock.unlock()
            return
        }
        endReason = reason
        let launched = process != nil
        lock.unlock()
        // Not launched yet: `start` applies the policy right after launch.
        if launched { applyStopPolicy(for: reason) }
    }

    private func applyStopPolicy(for reason: ProcessEndReason) {
        lock.lock()
        let process = self.process
        lock.unlock()
        guard let process, process.isRunning else { return }
        let pid = process.processIdentifier
        // `isRunning` is still true while the child is inside the kernel's exit path, where
        // a signal has no effect. Such a process is still signalled (a tree kill must still
        // reach its children), but the run is not reported as stopped by us. The check is
        // repeated right after the signal, because the child may have entered its exit
        // between the first check and the signal; see `currentEndReason(signaled:)`.
        // Recorded before the signal, so an outcome built right after a kill sees it.
        let exitingBefore = Self.hasExited(pid)
        lock.lock()
        stopSignalSent = !exitingBefore
        lock.unlock()
        defer {
            let exitingAfter = Self.hasExited(pid)
            lock.lock()
            exitingAtSignal = exitingAfter
            lock.unlock()
        }
        let policy = reason == .stalled ? options.stallStopPolicy ?? options.stopPolicy : options.stopPolicy
        switch policy {
        case .killTree:
            Self.signal(pid, SIGKILL, scope: .tree)
        case .kill(let scope):
            Self.signal(pid, SIGKILL, scope: scope)
        case .interruptThenKill(let grace, let scope):
            kill(pid, SIGINT)
            escalate(process, after: grace, scope: scope)
        case .terminateThenKill(let grace, let scope):
            kill(pid, SIGTERM)
            escalate(process, after: grace, scope: scope)
        }
    }

    private func escalate(_ process: Process, after grace: TimeInterval, scope: ProcessKillScope) {
        DispatchQueue.global().asyncAfter(deadline: .now() + max(0, grace)) {
            guard process.isRunning else { return }
            Self.signal(process.processIdentifier, SIGKILL, scope: scope)
        }
    }

    /// True when `pid` is exiting or gone: already reaped, a zombie, or inside the
    /// kernel's exit path (`P_WEXIT`), where a signal no longer has any effect.
    private static func hasExited(_ pid: Int32) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return false }
        if size == 0 { return true }
        return info.kp_proc.p_stat == SZOMB || info.kp_proc.p_flag & P_WEXIT != 0
    }

    private static func signal(_ pid: Int32, _ sig: Int32, scope: ProcessKillScope) {
        switch scope {
        case .processOnly:
            kill(pid, sig)
        case .directChildren:
            for child in TaskControlToken.childPIDs(of: pid) { kill(child, sig) }
            kill(pid, sig)
        case .tree:
            TaskControlToken.signalTree(pid, sig)
        }
    }

    // MARK: - Watchdogs

    private func scheduleWatchdogs() {
        if let timeout = options.timeout {
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + max(0, timeout))
            timer.setEventHandler { [weak self] in self?.stop(.timedOut) }
            add(timer)
        }
        if let stall = options.stallTimeout {
            let interval = options.stallCheckInterval ?? max(5, min(15, stall / 4))
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                // A paused process is silent by design: keep the clock fresh instead of killing it.
                if self.options.isSuspended?() == true {
                    self.touch()
                } else if self.probeMoved() {
                    self.touch()
                } else if self.silence() > stall {
                    self.stop(.stalled)
                }
            }
            add(timer)
        }
    }

    private func add(_ timer: DispatchSourceTimer) {
        lock.lock()
        let closed = timersClosed
        if !closed { timers.append(timer) }
        lock.unlock()
        // The process may already have exited; a timer started now would never be cancelled.
        if !closed { timer.resume() }
    }

    private func cancelTimers() {
        lock.lock()
        let timers = self.timers
        self.timers = []
        timersClosed = true
        lock.unlock()
        timers.forEach { $0.cancel() }
    }

    private func touch() {
        lock.lock()
        lastActivity = now()
        lock.unlock()
    }

    /// True when `stallProgressProbe` reports another value than at the last look.
    private func probeMoved() -> Bool {
        guard let probe = options.stallProgressProbe else { return false }
        let value = probe()
        lock.lock()
        defer { lock.unlock() }
        let moved = value != lastProbeValue
        lastProbeValue = value
        return moved
    }

    private func now() -> TimeInterval {
        options.stallClock?() ?? ProcessRunOptions.awakeSeconds()
    }

    private func silence() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return now() - lastActivity
    }

    // MARK: - State

    /// Returns the stop reason when a stop was requested before the launch.
    private func register(_ process: Process) -> ProcessEndReason? {
        let probeValue = options.stallProgressProbe?()
        lock.lock()
        defer { lock.unlock() }
        self.process = process
        lastActivity = now()
        lastProbeValue = probeValue
        return endReason
    }

    /// A timeout or stall that fired when the process was already exiting on its own is
    /// not a timeout: the run ended normally, as the old `runProcess` reported it. That
    /// is the case when no signal was sent, or when the process was exiting right after
    /// the signal and was not ended by one. A cancel is always reported.
    private func currentEndReason(signaled: Bool) -> ProcessEndReason? {
        lock.lock()
        defer { lock.unlock() }
        switch endReason {
        case .timedOut?, .stalled?:
            return stopSignalSent && (signaled || !exitingAtSignal) ? endReason : nil
        default:
            return endReason
        }
    }

    private var collectedStdout: Data {
        lock.lock()
        defer { lock.unlock() }
        return stdoutData
    }

    private var stderrTail: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: stderrData, as: UTF8.self)
    }

    private func consume(_ data: Data, from stream: ProcessStream) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        lastActivity = now()
        switch stream {
        case .stdout:
            if options.collectStdout { stdoutData.append(data) }
        case .stderr:
            stderrData.append(data)
            let limit = max(0, options.stderrTailBytes)
            if stderrData.count > limit { stderrData.removeFirst(stderrData.count - limit) }
        }
        guard options.lineStreams.contains(stream) else { return [] }
        var buffer = buffers[stream, default: Data()]
        buffer.append(data)
        var lines: [String] = []
        while let index = buffer.firstIndex(of: 0x0A) {
            lines.append(Self.line(from: buffer[buffer.startIndex..<index]))
            buffer.removeSubrange(buffer.startIndex...index)
        }
        buffers[stream] = buffer
        return lines.filter { !$0.isEmpty }
    }

    private func flushRemainders() -> [(ProcessStream, String)] {
        lock.lock()
        defer { lock.unlock() }
        var result: [(ProcessStream, String)] = []
        for stream in [ProcessStream.stdout, .stderr] {
            guard let buffer = buffers[stream], !buffer.isEmpty else { continue }
            var line = Self.line(from: buffer[...])
            if options.trimsUnterminatedLastLine { line = line.trimmingCharacters(in: .whitespacesAndNewlines) }
            if !line.isEmpty { result.append((stream, line)) }
        }
        buffers = [:]
        return result
    }

    private static func line(from data: Data.SubSequence) -> String {
        var line = String(decoding: data, as: UTF8.self)
        if line.hasSuffix("\r") { line.removeLast() }
        return line
    }

    private func finish(
        _ continuation: CheckedContinuation<ProcessOutcome, Error>,
        _ result: () throws -> ProcessOutcome
    ) {
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return
        }
        resumed = true
        lock.unlock()
        continuation.resume(with: Result { try result() })
    }
}
#endif
