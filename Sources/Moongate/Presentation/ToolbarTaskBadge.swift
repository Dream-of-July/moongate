/// The Tasks button describes current work, not every row in its popover.
struct ToolbarTaskBadge: Equatable {
    enum Lane: Equatable {
        case working(Double?)
        case paused
        case waiting

        /// Only live queue state can say a library task is moving or waiting.
        /// Queued drafts without a live owner are historical library rows.
        static func library(
            isLive: Bool, isQueued: Bool, hasProgressLane: Bool,
            isPaused: Bool, isWaitingForSlot: Bool, isWaitingForResumeSlot: Bool = false, shownProgress: Double?
        ) -> Self? {
            guard isLive else { return nil }
            if isQueued { return .waiting }
            guard hasProgressLane else { return nil } // E.g. failed, finished or cancelling.
            if isPaused { return .paused }
            if isWaitingForSlot || isWaitingForResumeSlot { return .waiting }
            return .working(shownProgress)
        }

        static func export(isWaitingForSlot: Bool, shownProgress: Double?) -> Self {
            isWaitingForSlot ? .waiting : .working(shownProgress)
        }
    }

    let running: Int
    let paused: Int
    let waiting: Int
    /// Never show a partial average as the progress of all running tasks.
    /// A genuine zero is a measurement, unlike a missing or nonfinite value.
    let progress: Double?

    init(_ lanes: [Lane]) {
        var running = 0
        var paused = 0
        var waiting = 0
        var known = 0
        var sum = 0.0
        for lane in lanes {
            switch lane {
            case .working(let fraction):
                running += 1
                if let fraction, fraction.isFinite {
                    known += 1
                    sum += min(max(fraction, 0), 1)
                }
            case .paused:
                paused += 1
            case .waiting:
                waiting += 1
            }
        }
        self.running = running
        self.paused = paused
        self.waiting = waiting
        progress = running > 0 && known == running ? sum / Double(running) : nil
    }

    /// These are static states. Only an actual running task draws the ring.
    var restingSymbol: String {
        switch (paused > 0, waiting > 0) {
        case (true, true): "list.bullet.circle"
        case (true, false): "pause.circle"
        case (false, true): "clock"
        case (false, false): "arrow.down.circle"
        }
    }
}
