import BackgroundTasks
import Foundation

/// One foreground transfer owns one system progress session. The existing
/// reader remains the only writer, even if launch arrives after the first bytes.
@MainActor
final class TransferActivity {
    private let id = (Bundle.main.bundleIdentifier ?? "Moongate") + ".save." + UUID().uuidString
    private var submitted = false
    private var task: BGContinuedProcessingTask?
    private var received: Int64 = 0
    private var total: Int64 = 0
    private var percent = -1
    private var finished = false
    private let didStart: () -> Void
    private let expired: () -> Void

    init(didStart: @escaping () -> Void, expired: @escaping () -> Void) {
        self.didStart = didStart
        self.expired = expired
    }

    func start() {
        let scheduler = BGTaskScheduler.shared
        guard !submitted, !finished, scheduler.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self] incoming in
            MainActor.assumeIsolated {
                guard let self, !self.finished, let active = incoming as? BGContinuedProcessingTask else {
                    incoming.setTaskCompleted(success: false)
                    return
                }
                self.task = active
                active.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self, !self.finished else { return }
                        self.expired()
                        self.finish(success: false)
                    }
                }
                self.didStart()
                self.report()
            }
        }) else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "正在存至本机", subtitle: "正在连接 Mac")
        request.strategy = .fail
        do {
            try scheduler.submit(request)
            submitted = true
        } catch {
            // The copy already has a short background assertion as fallback.
            PlaybackLog.note("存到手机：系统未接受持续后台任务，继续普通拷贝")
        }
    }

    func update(received: Int64, total: Int64) {
        guard !finished, total > 0, received >= self.received else { return }
        self.received = min(received, total)
        self.total = total
        report()
    }

    private func report() {
        guard let task, total > 0 else { return }
        // Reserve the final unit until the file and subtitles are committed.
        task.progress.totalUnitCount = total
        task.progress.completedUnitCount = min(received, total - 1)
        let value = Int(Double(received) / Double(total) * 100)
        guard value != percent else { return }
        percent = value
        let detail = received == total ? "正在保存字幕和视频" : "\(value)% · 共 \(total.formatted(.byteCount(style: .file)))"
        task.updateTitle("正在存至本机", subtitle: detail)
    }

    func finish(success: Bool) {
        guard !finished else { return }
        finished = true
        if let task {
            task.expirationHandler = nil
            if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
            task.setTaskCompleted(success: success)
            self.task = nil
        } else if submitted {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
        }
    }
}
