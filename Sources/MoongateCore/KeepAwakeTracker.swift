import Foundation

/// Decides whether the Mac should stay awake for the download queue.
///
/// A task counts while it is running and its stage, progress or transferred
/// data has changed within `stallLimit`. A task that shows no change for that long stops
/// counting until it moves again, so a hung download cannot keep the Mac
/// awake all night. The caller owns the actual power assertion.
public struct KeepAwakeTracker {
    public struct TaskActivity: Equatable, Sendable {
        public let id: UUID
        /// False for drafts, paused, cancelling and finished tasks.
        public let isRunning: Bool
        public let stage: String
        public let progress: Double?
        /// Grows whenever data arrives, for downloads without a percentage.
        public let transferTicks: Int

        public init(id: UUID, isRunning: Bool, stage: String, progress: Double?, transferTicks: Int = 0) {
            self.id = id
            self.isRunning = isRunning
            self.stage = stage
            self.progress = progress
            self.transferTicks = transferTicks
        }
    }

    public static let defaultStallLimit: TimeInterval = 30 * 60

    private let stallLimit: TimeInterval
    private let now: () -> Date
    private var running: [UUID: (activity: TaskActivity, lastChange: Date)] = [:]

    public init(
        stallLimit: TimeInterval = KeepAwakeTracker.defaultStallLimit,
        now: @escaping () -> Date = Date.init
    ) {
        self.stallLimit = stallLimit
        self.now = now
    }

    /// Records the current state of every task in the queue.
    public mutating func update(_ tasks: [TaskActivity]) {
        let date = now()
        var next: [UUID: (activity: TaskActivity, lastChange: Date)] = [:]
        for task in tasks where task.isRunning {
            if let known = running[task.id], known.activity == task {
                next[task.id] = known
            } else {
                next[task.id] = (task, date)
            }
        }
        running = next
    }

    /// Also changes with time alone: ask again periodically while it is true.
    public var shouldStayAwake: Bool {
        let date = now()
        return running.values.contains { date.timeIntervalSince($0.lastChange) < stallLimit }
    }
}
