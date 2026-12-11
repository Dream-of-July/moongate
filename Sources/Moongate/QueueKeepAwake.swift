import Combine
import Foundation
#if canImport(MoongateCore)
import MoongateCore
#endif

/// Holds one system activity while `KeepAwakeTracker` says the queue needs it.
/// The Mac does not go to sleep on its own; the display still may.
@MainActor
final class QueueKeepAwake {
    /// Begins an activity and returns the closure that ends it.
    typealias BeginActivity = @MainActor () -> (@MainActor () -> Void)

    private var tracker: KeepAwakeTracker
    private let beginActivity: BeginActivity
    private var endActivity: (@MainActor () -> Void)?
    private var subscription: AnyCancellable?
    private var stallTimer: Timer?

    var isHoldingActivity: Bool { endActivity != nil }

    init(
        activities: AnyPublisher<[KeepAwakeTracker.TaskActivity], Never>,
        tracker: KeepAwakeTracker = KeepAwakeTracker(),
        beginActivity: @escaping BeginActivity = QueueKeepAwake.beginSystemActivity
    ) {
        self.tracker = tracker
        self.beginActivity = beginActivity
        subscription = activities.sink { [weak self] tasks in
            self?.tracker.update(tasks)
            self?.reevaluate()
        }
    }

    convenience init(queue: QueueManager) {
        self.init(activities: queue.$items.map { $0.map(\.keepAwakeActivity) }.eraseToAnyPublisher())
    }

    /// Time alone can end the need (a stalled task), so this also runs on a timer.
    func reevaluate() {
        if tracker.shouldStayAwake {
            guard endActivity == nil else { return }
            endActivity = beginActivity()
            stallTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.reevaluate() }
            }
        } else {
            stallTimer?.invalidate()
            stallTimer = nil
            endActivity?()
            endActivity = nil
        }
    }

    private static func beginSystemActivity() -> (@MainActor () -> Void) {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Downloading and processing videos"
        )
        return { ProcessInfo.processInfo.endActivity(activity) }
    }
}
