import AppKit
import Combine
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

/// What the Dock tile shows for the queue: nothing when idle, otherwise the app icon with a thin
/// bar for the mean progress of the active tasks and a badge with how many there are.
struct DockProgress: Equatable {
    /// One queue task, reduced to what the Dock needs.
    struct Task: Equatable {
        var stage: QueueManager.ItemStage
        /// false for a draft that sits in the queue but was never started.
        var isStarted: Bool
        /// The task's own 0...1 progress; nil before the first report.
        var overallProgress: Double?
    }

    /// Tasks still being worked on (paused ones included).
    let activeCount: Int
    /// Mean progress of the active tasks, rounded to whole percents so a redraw happens only
    /// when the bar would visibly move. nil when nothing is active.
    let fraction: Double?

    static let idle = DockProgress(activeCount: 0, fraction: nil)

    var isIdle: Bool { activeCount == 0 }
    var badgeLabel: String? { isIdle ? nil : String(activeCount) }

    /// A started task that has not ended counts; one being cancelled does not (its progress is
    /// already cleared and it is about to end). A task without a report counts as 0.
    static func make(from tasks: [Task]) -> DockProgress {
        let active = tasks.filter { task in
            switch task.stage {
            case .queued: return task.isStarted
            case .downloading, .translating, .burning: return true
            case .cancelling, .done, .failed, .cancelled: return false
            }
        }
        guard !active.isEmpty else { return .idle }
        let total = active.reduce(0.0) { sum, task in
            guard let progress = task.overallProgress, progress.isFinite else { return sum }
            return sum + min(max(progress, 0), 1)
        }
        let mean = total / Double(active.count)
        return DockProgress(activeCount: active.count, fraction: (mean * 100).rounded() / 100)
    }
}

extension QueueManager.QueueItem {
    var dockProgressTask: DockProgress.Task {
        DockProgress.Task(stage: stage, isStarted: !isDeferredDraft, overallProgress: overallProgress)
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
            .map(DockProgress.make(from:))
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
        tile.badgeLabel = state.badgeLabel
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
