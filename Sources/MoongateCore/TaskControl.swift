import Foundation

#if os(Windows)
/// Windows 没有 POSIX 信号。给出同名占位常量让共享代码编译；
/// 语义映射：SIGSTOP/SIGCONT → 不支持（no-op，进程级暂停不可用）；
/// SIGINT/SIGKILL → taskkill 终止（/T 连子进程）。详见 docs/WINDOWS.md。
let SIGSTOP: Int32 = 17
let SIGCONT: Int32 = 19
let SIGINT: Int32 = 2
let SIGKILL: Int32 = 9
#endif

/// 单个任务的暂停 / 取消令牌。下载（yt-dlp+ffmpeg）与烧录（ffmpeg）通过向进程树发
/// SIGSTOP/SIGCONT 实现真正的暂停；翻译（纯网络）在分块之间检查暂停闸门。
/// 一个 TaskControlToken 服务一个队列项的整条流水线，跨阶段复用。
/// Windows 上进程级暂停不可用（SIGSTOP/SIGCONT 为 no-op），取消仍有效。
public final class TaskControlToken: @unchecked Sendable {
    private let lock = NSLock()
    /// Paused through this token itself (`pause()` / `resume()`).
    private var ownPaused = false
    /// A linked child (`makeLinkedChild()`): its parent is paused. Always false for a
    /// token without a parent.
    private var parentPaused = false
    /// What every gate, signal and `isPaused` goes by. Read under `lock`.
    private var paused: Bool { ownPaused || parentPaused }
    private var cancelled = false
    /// Children made by `makeLinkedChild()`; held weakly, a finished child just drops out.
    private var children: [WeakChild] = []
    /// 当前阶段正在运行的子进程 pid（下载/烧录阶段非 0）
    private var activePID: Int32 = 0
    /// The child process runs in the background band (`setBackgroundPriority`).
    /// Independent of the pause: neither changes the other.
    private var backgroundPriority = false
    /// 暂停态下等待恢复的续延（翻译阶段用）；带票据以支持 Task 取消时摘除
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

    /// 信号发送统一走串行后台队列：pgrep 枚举进程树有可感耗时，不能卡主线程；
    /// 串行保证 pause→resume 连点时信号顺序不乱。
    static let signalQueue = DispatchQueue(label: "moongate.taskcontrol.signal", qos: .userInitiated)

    private struct WeakChild {
        weak var token: TaskControlToken?
    }

    public init() {}

    public var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return paused }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    /// The child process the current stage runs, or 0. The job record notes it, so a
    /// resumed run can tell an orphan left by a force quit from a dead process.
    public var currentPID: Int32 { lock.lock(); defer { lock.unlock() }; return activePID }

    /// Every child process running for this token now: those of its linked children
    /// first, then its own. Empty when none runs. With no linked child this is
    /// `[currentPID]` or nothing.
    public var currentPIDs: [Int32] {
        lock.lock()
        let own = activePID
        let linked = children.compactMap(\.token)
        lock.unlock()
        return linked.flatMap(\.currentPIDs) + (own != 0 ? [own] : [])
    }

    /// A token for work that runs beside this token's own (the background playback
    /// conversion). Pausing, resuming and cancelling this token reach the child too;
    /// cancelling the child leaves this token alone. The child has its own pause on top:
    /// it is paused while either it or this token is, so it can stay paused after this
    /// token resumes (until its slot is back). Made from a paused or cancelled token, it
    /// starts paused or cancelled.
    public func makeLinkedChild() -> TaskControlToken {
        let child = TaskControlToken()
        lock.lock()
        // Nobody else holds the child yet, and the lock order is always parent → child.
        child.lock.lock()
        child.parentPaused = paused
        child.cancelled = cancelled
        child.lock.unlock()
        children.removeAll { $0.token == nil }
        children.append(WeakChild(token: child))
        lock.unlock()
        return child
    }

    /// The parent's pause reaches a linked child. Signals and waiters follow the change
    /// of the child's effective pause only.
    private func setParentPaused(_ value: Bool) {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        let wasPaused = paused
        parentPaused = value
        let isPausedNow = paused
        let pid = activePID
        var pending: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
        if wasPaused, !isPausedNow {
            pending = waiters
            waiters.removeAll()
        }
        let linked = children.compactMap(\.token)
        lock.unlock()
        guard wasPaused != isPausedNow else { return }
        if pid != 0 {
            let signal = isPausedNow ? SIGSTOP : SIGCONT
            Self.signalQueue.async { Self.signalTree(pid, signal) }
        }
        for waiter in pending { waiter.continuation.resume() }
        for child in linked { child.setParentPaused(isPausedNow) }
    }

    /// 子进程启动后登记其 pid；阶段结束传 0 注销。
    public func setActivePID(_ pid: Int32) {
        lock.lock()
        activePID = pid
        let shouldPause = paused && pid != 0
        let lowers = backgroundPriority && pid != 0
        lock.unlock()
        if lowers { syncBackgroundPriority() }
        if shouldPause {
            Self.signalQueue.async { Self.signalTree(pid, SIGSTOP) }
        }
    }

    /// Whether the child process runs in the background band.
    public var runsAtBackgroundPriority: Bool { lock.lock(); defer { lock.unlock() }; return backgroundPriority }

    /// Moves the child process, and any it starts, to the background band
    /// (lower CPU and I/O priority), or back; one started later follows. Used
    /// while the app decodes a video itself (TV4), so a background conversion
    /// yields without stopping. A pause stays as it was. Mac only; elsewhere
    /// only the flag is kept.
    public func setBackgroundPriority(_ on: Bool) {
        lock.lock()
        guard backgroundPriority != on else { lock.unlock(); return }
        backgroundPriority = on
        let pid = activePID
        lock.unlock()
        if pid != 0 { syncBackgroundPriority() }
    }

    /// Puts the child process in the band the flag says when the queue gets to
    /// it, not when this was called: a new pid registered while the flag flips
    /// back would otherwise queue its lowering after the restore and leave the
    /// process lowered for good.
    private func syncBackgroundPriority() {
        Self.signalQueue.async { [self] in
            lock.lock()
            let on = backgroundPriority
            let pid = activePID
            lock.unlock()
            Self.setBackgroundPriority(on, tree: pid)
        }
    }

    @discardableResult
    public func pause() -> Bool {
        lock.lock()
        guard !cancelled, !ownPaused else { lock.unlock(); return false }
        let wasPaused = paused
        ownPaused = true
        let pid = activePID
        let linked = children.compactMap(\.token)
        lock.unlock()
        if pid != 0, !wasPaused {
            Self.signalQueue.async { Self.signalTree(pid, SIGSTOP) }
        }
        for child in linked { child.setParentPaused(true) }
        return true
    }

    @discardableResult
    public func resume() -> Bool {
        lock.lock()
        guard ownPaused else { lock.unlock(); return false }
        ownPaused = false
        // A linked child whose parent is still paused stays paused.
        let isPausedNow = paused
        let pid = activePID
        var pending: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
        if !isPausedNow {
            pending = waiters
            waiters.removeAll()
        }
        let linked = children.compactMap(\.token)
        lock.unlock()
        if pid != 0, !isPausedNow {
            Self.signalQueue.async { Self.signalTree(pid, SIGCONT) }
        }
        for waiter in pending { waiter.continuation.resume() }
        if !isPausedNow {
            for child in linked { child.setParentPaused(false) }
        }
        return true
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let pid = activePID
        let pending = waiters
        waiters.removeAll()
        // 取消时若处于暂停态，先 SIGCONT 让进程能响应后续 SIGINT/SIGKILL
        let wasPaused = paused
        ownPaused = false
        parentPaused = false
        let linked = children.compactMap(\.token)
        lock.unlock()
        for child in linked { child.cancel() }
        if pid != 0 {
            Self.signalQueue.async {
                if wasPaused { Self.signalTree(pid, SIGCONT) }
                // 令牌取消独立生效（不依赖调用方配对 Task.cancel）：
                // 先 SIGINT 走子进程自身清理，3 秒未退则进程树 SIGKILL 兜底。
                #if os(Windows)
                Self.signalTree(pid, SIGINT)
                #else
                kill(pid, SIGINT)
                #endif
                Self.signalQueue.asyncAfter(deadline: .now() + 3) {
                    Self.signalTree(pid, SIGKILL)
                }
            }
        }
        for waiter in pending { waiter.continuation.resume() }
    }

    /// 翻译等无子进程的阶段在每个工作单元前调用：暂停时挂起直到 resume，取消时抛出。
    /// 同时响应 Swift Task 取消（任务组某块抛错隐式取消兄弟任务时，挂起者会被唤醒并抛出，
    /// 不会永远卡在闸门里）。
    public func gate() async throws {
        if Task.isCancelled || isCancelled { throw MoongateError.cancelled }
        while true {
            let waitNeeded: Bool = {
                lock.lock(); defer { lock.unlock() }
                return paused && !cancelled
            }()
            if !waitNeeded { break }
            let ticket = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    lock.lock()
                    // 挂起前再查一次：取消（含 Task 取消）/已恢复 都不入队，直接放行。
                    if !paused || cancelled || Task.isCancelled {
                        lock.unlock()
                        c.resume()
                        return
                    }
                    waiters.append((ticket, c))
                    lock.unlock()
                }
            } onCancel: {
                self.wakeWaiter(ticket)
            }
            if Task.isCancelled || isCancelled { throw MoongateError.cancelled }
        }
        if Task.isCancelled || isCancelled { throw MoongateError.cancelled }
    }

    private func wakeWaiter(_ ticket: UUID) {
        lock.lock()
        guard let index = waiters.firstIndex(where: { $0.id == ticket }) else {
            lock.unlock()
            return
        }
        let continuation = waiters[index].continuation
        waiters.remove(at: index)
        lock.unlock()
        continuation.resume()
    }

    #if os(Windows)
    /// Windows：暂停/恢复不支持（no-op）；SIGINT/SIGKILL 用 taskkill /T 连子进程终止。
    static func signalTree(_ pid: Int32, _ sig: Int32) {
        guard pid > 0 else { return }
        guard sig == SIGINT || sig == SIGKILL else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\taskkill.exe")
        p.arguments = ["/PID", String(pid), "/T", "/F"]
        try? p.run()
        p.waitUntilExit()
    }

    /// Windows: no background band is used.
    static func setBackgroundPriority(_ on: Bool, tree pid: Int32) {}
    #else
    /// 向 pid 及其全部子孙进程发信号。SIGSTOP 先停父进程再停子孙（防止枚举与暂停之间
    /// fork 出的新子进程逃逸继续跑）；其余信号先子后父。
    static func signalTree(_ pid: Int32, _ sig: Int32) {
        guard pid > 0 else { return }
        if sig == SIGSTOP {
            kill(pid, sig)
            for child in childPIDs(of: pid) { signalTree(child, sig) }
        } else {
            for child in childPIDs(of: pid) { signalTree(child, sig) }
            kill(pid, sig)
        }
    }

    /// The process and its descendants into the background band, or out of it.
    static func setBackgroundPriority(_ on: Bool, tree pid: Int32) {
        guard pid > 0 else { return }
        #if os(macOS)
        _ = setpriority(PRIO_DARWIN_PROCESS, UInt32(pid), on ? PRIO_DARWIN_BG : 0)
        #endif
        for child in childPIDs(of: pid) { setBackgroundPriority(on, tree: child) }
    }

    static func childPIDs(of pid: Int32) -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", String(pid)]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }
    #endif
}
