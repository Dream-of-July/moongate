import AppKit
import Combine
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

/// What the Dock tile shows for the queue: nothing when idle, otherwise the app icon with a thin
/// bar for the progress of the current batch. No badge: a red badge on the Mac reads as
/// "something is waiting for you", and paused tasks would count in it too.
struct DockProgress: Equatable {
    /// One queue task, reduced to what the Dock needs.
    struct Task: Equatable {
        var id: UUID
        var stage: QueueManager.ItemStage
        /// false for a draft that sits in the queue but was never started.
        var isStarted: Bool
        /// The task's own 0...1 progress; nil before the first report.
        var overallProgress: Double?

        /// A started task that has not ended; one being cancelled does not count (its progress
        /// is already cleared and it is about to end). Paused tasks keep their stage and count.
        var isActive: Bool {
            switch stage {
            case .queued: return isStarted
            case .downloading, .translating, .burning: return true
            case .cancelling, .done, .failed, .cancelled: return false
            }
        }
    }

    /// Tasks still being worked on (paused ones included).
    let activeCount: Int
    /// Progress of the current batch, rounded to whole percents so a redraw happens only when
    /// the bar would visibly move. nil when nothing is active.
    let fraction: Double?

    static let idle = DockProgress(activeCount: 0, fraction: nil)

    var isIdle: Bool { activeCount == 0 }

    /// One snapshot on its own, as a fresh batch: the mean of the active tasks.
    static func make(from tasks: [Task]) -> DockProgress {
        var batch = DockProgressBatch()
        return batch.update(tasks)
    }
}

/// The tasks that have been active since the Dock was last idle. A member that ended (done,
/// failed, cancelled, being cancelled or gone from the queue) counts as finished, so a task
/// completing never pulls the bar back. The batch empties once nothing is active.
struct DockProgressBatch: Equatable {
    private(set) var members: [UUID] = []

    mutating func update(_ tasks: [Task]) -> DockProgress {
        let active = tasks.filter(\.isActive)
        guard !active.isEmpty else {
            members = []
            return .idle
        }
        for task in active where !members.contains(task.id) {
            members.append(task.id)
        }
        let activeByID = Dictionary(active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let total = members.reduce(0.0) { sum, id in
            guard let task = activeByID[id] else { return sum + 1 }
            guard let progress = task.overallProgress, progress.isFinite else { return sum }
            return sum + min(max(progress, 0), 1)
        }
        let mean = total / Double(members.count)
        return DockProgress(activeCount: active.count, fraction: (mean * 100).rounded() / 100)
    }

    typealias Task = DockProgress.Task
}

extension QueueManager.QueueItem {
    var dockProgressTask: DockProgress.Task {
        DockProgress.Task(id: id, stage: stage, isStarted: !isDeferredDraft, overallProgress: overallProgress)
    }
}

/// Mirrors the queue onto the Dock tile, at most twice a second.
@MainActor
final class DockProgressController {
    typealias Render = @MainActor (DockProgress) -> Void

    /// At most two redraws a second; the latest state always lands.
    static let minimumInterval: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(500)

    private var subscription: AnyCancellable?
    private(set) var shown: DockProgress = .idle

    init(tasks: AnyPublisher<[DockProgress.Task], Never>, render: @escaping Render) {
        subscription = tasks
            .scan((DockProgressBatch(), DockProgress.idle)) { previous, tasks in
                var batch = previous.0
                let state = batch.update(tasks)
                return (batch, state)
            }
            .map(\.1)
            .removeDuplicates()
            .throttle(for: Self.minimumInterval, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, state != self.shown else { return }
                    self.shown = state
                    render(state)
                }
            }
    }

    convenience init(queue: QueueManager) {
        self.init(
            tasks: queue.$items.map { $0.map(\.dockProgressTask) }.eraseToAnyPublisher(),
            render: DockProgressController.renderOnDockTile
        )
    }

    /// The app icon with the bar while work is active; the plain tile again when idle.
    private static func renderOnDockTile(_ state: DockProgress) {
        let tile = NSApp.dockTile
        if let fraction = state.fraction {
            let view = NSHostingView(rootView: DockTileProgressView(
                icon: NSApp.applicationIconImage,
                fraction: fraction
            ))
            view.frame = NSRect(origin: .zero, size: tile.size)
            tile.contentView = view
        } else {
            tile.contentView = nil
        }
        // Clears a badge an earlier version may have left on the tile.
        tile.badgeLabel = nil
        tile.display()
    }
}

/// The Dock tile while the queue works: the icon, and a thin bar near its bottom edge.
private struct DockTileProgressView: View {
    let icon: NSImage
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let width = size.width * 0.7
            let height = max(4, (size.height * 0.055).rounded())
            ZStack(alignment: .bottom) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size.width, height: size.height)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.black.opacity(0.45))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(height, width * fraction))
                }
                .frame(width: width, height: height)
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.6), lineWidth: 0.5))
                .padding(.bottom, size.height * 0.12)
            }
        }
    }
}
