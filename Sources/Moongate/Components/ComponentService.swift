import Foundation
import MoongateCore
import Observation

// MARK: Manager seam

/// What the app asks of the component manager. `ComponentManager` is the real one; tests
/// use a fake, so no test touches the components directory or the network.
protocol ComponentManaging: AnyObject, Sendable {
    func statuses() async -> [ManagedComponentStatus]
    func ensureReady(
        components: [ManagedComponentID],
        progress: @escaping ComponentManager.ProgressHandler
    ) async throws -> [ManagedComponentID: ComponentLocator.Location]
    func updateIfDue(progress: @escaping ComponentManager.ProgressHandler) async -> [ManagedComponentID: ComponentUpdateOutcome]
    func updateNow(
        after kind: ComponentFailureKind,
        progress: @escaping ComponentManager.ProgressHandler
    ) async -> [ManagedComponentID: ComponentUpdateOutcome]
    func forceUpdate(
        _ id: ManagedComponentID,
        progress: @escaping ComponentManager.ProgressHandler
    ) async throws -> ComponentUpdateOutcome
    func rollback(_ id: ManagedComponentID) async throws -> ManagedComponentRecord
}

extension ComponentManager: ComponentManaging {}

// MARK: Repair routing

/// What fixes a failure that names a download component. yt-dlp and deno are prepared by
/// the app; ffmpeg still comes from Homebrew, so only it opens the component sheet.
enum DownloadComponentRepair: Equatable, Sendable {
    /// Outdated downloader, or deno missing/too old: update right away (`updateNow`).
    case update(ComponentFailureKind)
    /// yt-dlp itself is missing: install the managed copy (`ensureReady`).
    case install
    /// ffmpeg is the missing piece: open the existing Homebrew guidance.
    case homebrewSheet

    /// Whether the app can do this repair itself, without a sheet.
    var isAutomatic: Bool { self != .homebrewSheet }

    /// One automatic repair that fixes all of these: an outdated downloader's update also
    /// installs whatever is missing, then installing yt-dlp (which prepares deno too), then
    /// the runtime alone. nil when none of them is automatic.
    static func covering(_ repairs: [DownloadComponentRepair]) -> DownloadComponentRepair? {
        if repairs.contains(.update(.outdatedDownloader)) { return .update(.outdatedDownloader) }
        if repairs.contains(.install) { return .install }
        if repairs.contains(.update(.missingScriptRuntime)) { return .update(.missingScriptRuntime) }
        return nil
    }

    private static let ffmpegMarkers = ["ffmpeg", "ffprobe"]
    private static let runtimeMarkers = [
        "deno", "javascript runtime", "js runtime", "script runtime",
    ]

    /// The repair for a classified failure. `text` is the shown reason plus its detail;
    /// `ffmpegMissing` is asked only when the text names no component (for example the
    /// generic "burning in subtitles needs the video processing component").
    static func repair(
        kind: LinkFailureKind?,
        text: String,
        ffmpegMissing: () -> Bool
    ) -> DownloadComponentRepair? {
        switch kind {
        case .componentOutdated:
            return .update(.outdatedDownloader)
        case .componentMissing:
            let lower = text.lowercased()
            if ffmpegMarkers.contains(where: lower.contains) { return .homebrewSheet }
            if runtimeMarkers.contains(where: lower.contains) { return .update(.missingScriptRuntime) }
            if lower.contains("yt-dlp") { return .install }
            return ffmpegMissing() ? .homebrewSheet : .install
        default:
            return nil
        }
    }

    /// The repair for a failed download: typed "binary not found" first, then the text.
    static func repair(for error: Error, reason: String, ffmpegMissing: () -> Bool) -> DownloadComponentRepair? {
        if case MoongateError.binaryNotFound(let name) = error {
            return name == "yt-dlp" ? .install : .homebrewSheet
        }
        return repair(
            kind: LinkFailureClassifier.classify(diagnostic: reason),
            text: reason,
            ffmpegMissing: ffmpegMissing
        )
    }

    /// For an add card's failure.
    static func repair(for issue: NewDownloadIssue, ffmpegMissing: () -> Bool) -> DownloadComponentRepair? {
        guard issue.recovery == .components else { return nil }
        return repair(
            kind: issue.kind,
            text: [issue.reason, issue.detail ?? ""].joined(separator: " "),
            ffmpegMissing: ffmpegMissing
        )
    }
}

/// Preparing failed and there was no Homebrew/PATH copy to fall back on.
struct ComponentPreparationFailed: Error, Equatable {
    let reason: String
}

// MARK: Service

/// The app's single owner of yt-dlp and deno: first-use preparation before a link is read or
/// a download starts, the daily freshness check, the update after an "outdated" or "missing
/// runtime" failure, and the manual check/rollback in the component sheet and Settings.
///
/// Shared by the add queue and the download queue; concurrent requests wait on the same
/// preparation or update instead of starting another.
@MainActor
@Observable
final class ComponentService {
    /// What a card or queue item shows while it waits for components.
    struct Activity: Equatable {
        enum Purpose: Equatable {
            case preparing
            case updating
        }

        var purpose: Purpose
        var component: ManagedComponentID?
        /// 0...1 across all components of this operation; nil before the first report.
        var fraction: Double?

        /// 「正在准备下载组件…」 or 「正在更新下载组件…」, with the percentage once known.
        @MainActor
        func line(_ localizer: Localizer) -> String {
            Self.line(localizer.t(purpose == .preparing ? L.Components.preparing : L.Components.updating), fraction)
        }

        /// The same line in the core language (queue status text is written outside views).
        func line() -> String {
            Self.line(CoreL10n.t(purpose == .preparing ? L.Components.preparing : L.Components.updating), fraction)
        }

        private static func line(_ base: String, _ fraction: Double?) -> String {
            guard let fraction, fraction > 0 else { return base }
            return base + " \(Int((fraction * 100).rounded()))%"
        }
    }

    /// A manual check or rollback started from the sheet or Settings.
    struct ManualOperation: Equatable {
        enum Kind: Equatable {
            case checking
            case rollingBack
        }

        let component: ManagedComponentID
        let kind: Kind
        var fraction: Double?
    }

    /// The last manual result for one component, shown as one line under its row.
    enum ManualResult: Equatable {
        case installed(version: String)
        case updated(from: String, to: String)
        case alreadyCurrent(version: String)
        case overridden
        case rolledBack(to: String)
        case failed(String)
    }

    private(set) var statuses: [ManagedComponentStatus] = []
    /// Where ffmpeg (from Homebrew) is, or nil when it is missing.
    private(set) var ffmpegLocation: ComponentLocator.Location?
    private(set) var hasLoadedStatuses = false
    /// A first-use preparation or a failure-driven update that cards and queue items wait on.
    private(set) var activity: Activity?
    private(set) var manualOperation: ManualOperation?
    private(set) var manualResults: [ManagedComponentID: ManualResult] = [:]

    var isEnabled: Bool { manager != nil }

    @ObservationIgnored private let manager: (any ComponentManaging)?
    @ObservationIgnored private let ffmpegProbe: @Sendable () -> ComponentLocator.Location?
    @ObservationIgnored private var preparation: Task<Result<Void, ComponentPreparationFailed>, Never>?
    @ObservationIgnored private var recovery: (repair: DownloadComponentRepair, task: Task<Bool, Never>)?
    @ObservationIgnored private var observers: [UUID: @MainActor (Activity) -> Void] = [:]
    @ObservationIgnored private var dailyCheck: Task<Bool, Never>?
    /// Set once yt-dlp and deno were made usable in this session (managed, overridden, or the
    /// Homebrew fallback after a failed install), so later downloads do not try again.
    @ObservationIgnored private(set) var isPrepared = false

    /// `manager == nil`: component management is off (tests that do not exercise it). Every
    /// operation is then a no-op and the UI hides the managed rows.
    init(
        manager: (any ComponentManaging)?,
        ffmpegProbe: @escaping @Sendable () -> ComponentLocator.Location? = { nil }
    ) {
        self.manager = manager
        self.ffmpegProbe = ffmpegProbe
    }

    /// The real machine: `<support>/components`, GitHub releases, ffmpeg from Homebrew.
    static func standard() -> ComponentService {
        ComponentService(
            manager: ComponentManager.standard(),
            ffmpegProbe: { ComponentLocator.standard.locate(.ffmpeg) }
        )
    }

    /// Off: nothing is prepared or updated.
    static var disabled: ComponentService { ComponentService(manager: nil) }

    func status(of id: ManagedComponentID) -> ManagedComponentStatus? {
        statuses.first { $0.component == id }
    }

    var ffmpegMissing: Bool { hasLoadedStatuses && ffmpegLocation == nil }

    // MARK: Status

    func refreshStatuses() async {
        guard let manager else { return }
        let probe = ffmpegProbe
        async let ffmpeg = Task.detached(priority: .utility) { probe() }.value
        statuses = await manager.statuses()
        ffmpegLocation = await ffmpeg
        hasLoadedStatuses = true
    }

    // MARK: First use

    /// Makes sure yt-dlp and deno are usable before a link is read or a download starts.
    /// Returns at once when that was already done in this session. While an install runs,
    /// `onActivity` receives progress; concurrent callers wait on the same preparation.
    /// Throws `ComponentPreparationFailed` only when there is no copy at all to fall back on.
    func prepareForDownload(onActivity: (@MainActor (Activity) -> Void)? = nil) async throws {
        guard let manager, !isPrepared else { return }
        let observer = UUID()
        if let onActivity {
            observers[observer] = onActivity
            if let activity, activity.purpose == .preparing { onActivity(activity) }
        }
        defer { observers[observer] = nil }

        let task: Task<Result<Void, ComponentPreparationFailed>, Never>
        if let preparation {
            task = preparation
        } else {
            let order = ManagedComponentID.allCases
            let relay = progressRelay(purpose: .preparing, order: order)
            task = Task {
                do {
                    _ = try await manager.ensureReady(components: order, progress: relay)
                    return .success(())
                } catch {
                    return .failure(ComponentPreparationFailed(reason: Self.describe(error)))
                }
            }
            preparation = task
        }
        let result = await task.value
        if preparation == task {
            preparation = nil
            if activity?.purpose == .preparing { activity = nil }
            if case .success = result { isPrepared = true }
            await refreshStatuses()
        }
        if case .failure(let failure) = result { throw failure }
    }

    // MARK: After a failure

    /// Runs the repair for a failed read or download. Returns true when something was actually
    /// installed or updated, so the caller retries once; false when nothing changed (already
    /// latest, an environment override, or the update failed). `.homebrewSheet` is never run
    /// here. Concurrent requests for the same repair share one run.
    @discardableResult
    func repair(_ repair: DownloadComponentRepair, onActivity: (@MainActor (Activity) -> Void)? = nil) async -> Bool {
        guard let manager, repair.isAutomatic else { return false }
        let observer = UUID()
        if let onActivity {
            observers[observer] = onActivity
            if let activity, activity.purpose == .updating { onActivity(activity) }
        }
        defer { observers[observer] = nil }

        let task: Task<Bool, Never>
        if let recovery, recovery.repair == repair {
            task = recovery.task
        } else {
            switch repair {
            case .update(let kind):
                let order = ComponentUpdatePolicy.componentsToUpdateNow(for: kind)
                let relay = progressRelay(purpose: .updating, order: order)
                activity = Activity(purpose: .updating, component: order.first, fraction: nil)
                task = Task {
                    let outcomes = await manager.updateNow(after: kind, progress: relay)
                    return outcomes.values.contains(where: Self.changedSomething)
                }
            case .install:
                // A missing yt-dlp: forget an earlier preparation and install again.
                isPrepared = false
                let order = ManagedComponentID.allCases
                let relay = progressRelay(purpose: .updating, order: order)
                activity = Activity(purpose: .updating, component: order.first, fraction: nil)
                task = Task {
                    do {
                        let ready = try await manager.ensureReady(components: order, progress: relay)
                        return ready[.ytDlp] != nil
                    } catch {
                        return false
                    }
                }
            case .homebrewSheet:
                return false
            }
            recovery = (repair, task)
        }
        let changed = await task.value
        if recovery?.task == task {
            recovery = nil
            if activity?.purpose == .updating { activity = nil }
            if repair == .install, changed { isPrepared = true }
            await refreshStatuses()
        }
        return changed
    }

    private static func changedSomething(_ outcome: ComponentUpdateOutcome) -> Bool {
        switch outcome {
        case .installed, .updated: return true
        case .alreadyCurrent, .notDue, .overriddenByEnvironment, .failed: return false
        }
    }

    // MARK: Daily freshness

    /// Some time after launch, and only once nothing is running, checks managed components
    /// for a new release (at most once per 24 h each, enforced by the manager). Never
    /// interrupts a task: while `isIdle` is false it waits and asks again. Silent: results
    /// only refresh the statuses. Returns true when the check ran.
    @discardableResult
    func scheduleDailyCheck(
        after delay: Duration = .seconds(20),
        pollInterval: Duration = .seconds(30),
        isIdle: @escaping @MainActor () -> Bool
    ) -> Task<Bool, Never> {
        if let dailyCheck { return dailyCheck }
        let task = Task { [weak self] () -> Bool in
            try? await Task.sleep(for: delay)
            while !Task.isCancelled {
                guard let self else { return false }
                if isIdle(), self.preparation == nil, self.recovery == nil, self.manualOperation == nil {
                    break
                }
                try? await Task.sleep(for: pollInterval)
            }
            guard !Task.isCancelled, let self, let manager = self.manager else { return false }
            _ = await manager.updateIfDue(progress: { _ in })
            await self.refreshStatuses()
            return true
        }
        dailyCheck = task
        return task
    }

    func cancelDailyCheck() {
        dailyCheck?.cancel()
        dailyCheck = nil
    }

    // MARK: Manual

    /// 「立即检查更新」: checks one component now and installs a newer release (or a first
    /// managed copy). The result is kept as one line for that component.
    func checkNow(_ id: ManagedComponentID) async {
        guard let manager, manualOperation == nil else { return }
        manualOperation = ManualOperation(component: id, kind: .checking, fraction: nil)
        manualResults[id] = nil
        let relay: ComponentManager.ProgressHandler = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.manualOperation?.component == progress.component else { return }
                self.manualOperation?.fraction = progress.fraction
            }
        }
        let result: ManualResult
        do {
            switch try await manager.forceUpdate(id, progress: relay) {
            case .installed(let version): result = .installed(version: version)
            case .updated(let from, let to): result = .updated(from: from, to: to)
            case .alreadyCurrent(let version): result = .alreadyCurrent(version: version)
            case .overriddenByEnvironment: result = .overridden
            case .failed(let reason): result = .failed(reason)
            case .notDue: result = .failed(CoreL10n.t(L.Components.resultUnknown))
            }
        } catch {
            result = .failed(Self.describe(error))
        }
        manualResults[id] = result
        manualOperation = nil
        await refreshStatuses()
    }

    /// 「回到上一版」: restores the kept previous version.
    func rollBack(_ id: ManagedComponentID) async {
        guard let manager, manualOperation == nil else { return }
        manualOperation = ManualOperation(component: id, kind: .rollingBack, fraction: nil)
        manualResults[id] = nil
        do {
            let record = try await manager.rollback(id)
            manualResults[id] = .rolledBack(to: record.version)
        } catch {
            manualResults[id] = .failed(Self.describe(error))
        }
        manualOperation = nil
        await refreshStatuses()
    }

    // MARK: Progress

    private func progressRelay(
        purpose: Activity.Purpose,
        order: [ManagedComponentID]
    ) -> ComponentManager.ProgressHandler {
        { [weak self] progress in
            Task { @MainActor in self?.receive(progress, purpose: purpose, order: order) }
        }
    }

    private func receive(_ progress: ComponentInstallProgress, purpose: Activity.Purpose, order: [ManagedComponentID]) {
        let index = Double(order.firstIndex(of: progress.component) ?? 0)
        let overall = (index + progress.fraction) / Double(max(order.count, 1))
        let next = Activity(purpose: purpose, component: progress.component, fraction: min(max(overall, 0), 1))
        activity = next
        for observer in observers.values { observer(next) }
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
