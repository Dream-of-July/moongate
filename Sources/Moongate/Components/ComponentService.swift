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

/// Which component problem a failure is, when the code that produced it knows. Routing by
/// this type comes before reading the failure text.
enum ComponentProblem: Equatable, Sendable {
    /// Burning subtitles needs an ffmpeg that can render them (libass, Homebrew's ffmpeg-full).
    /// A plain ffmpeg that can only merge does not help.
    case subtitleRenderer
    /// The app could not prepare yt-dlp and deno before a read or a download.
    case preparation
}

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

    /// The repair for a typed component problem.
    static func repair(for problem: ComponentProblem) -> DownloadComponentRepair {
        switch problem {
        case .subtitleRenderer: return .homebrewSheet
        case .preparation: return .install
        }
    }

    /// A problem recognisable from text the app wrote itself, in any of its languages
    /// (queue failures are kept as text only).
    static func problem(in text: String) -> ComponentProblem? {
        let lower = text.lowercased()
        func mentions(_ key: String) -> Bool {
            ResolvedLanguage.allCases.contains { language in
                lower.contains(LocalizedStrings.string(key, language: language).lowercased())
            }
        }
        if mentions(L.Download.failureSubtitleComponentMissing) { return .subtitleRenderer }
        if mentions(L.Components.preparationFailed) { return .preparation }
        return nil
    }

    /// The repair for a classified failure. `text` is the shown reason plus its detail.
    /// `ffmpegMissing` means "no ffmpeg at all, so nothing can merge": it is asked only when
    /// the text names no component. Burning subtitles needs more than that (an ffmpeg with
    /// libass); that failure is routed by `ComponentProblem.subtitleRenderer` instead.
    static func repair(
        kind: LinkFailureKind?,
        text: String,
        ffmpegMissing: () -> Bool
    ) -> DownloadComponentRepair? {
        switch kind {
        case .componentOutdated:
            return .update(.outdatedDownloader)
        case .componentMissing:
            if let problem = problem(in: text) { return repair(for: problem) }
            let lower = text.lowercased()
            if ffmpegMarkers.contains(where: lower.contains) { return .homebrewSheet }
            if runtimeMarkers.contains(where: lower.contains) { return .update(.missingScriptRuntime) }
            if lower.contains("yt-dlp") { return .install }
            return ffmpegMissing() ? .homebrewSheet : .install
        default:
            return nil
        }
    }

    /// The repair for a classified failure. Only component kinds have one.
    /// `ffmpegMissing` is asked only when the failure does not say which component.
    static func repair(for failure: MoongateCore.Failure, ffmpegMissing: () -> Bool) -> DownloadComponentRepair? {
        switch failure.kind {
        case .componentOutdated:
            return .update(.outdatedDownloader)
        case .componentMissing:
            switch failure.component {
            case .preparation?: return repair(for: .preparation)
            case .subtitleRenderer?: return repair(for: .subtitleRenderer)
            case .ffmpeg?: return .homebrewSheet
            case .deno?: return .update(.missingScriptRuntime)
            case .ytDlp?: return .install
            case .unrecognized?, nil: return ffmpegMissing() ? .homebrewSheet : .install
            }
        default:
            return nil
        }
    }

    /// The repair for a failed download: the classified failure first, then typed
    /// "binary not found", then the text.
    static func repair(for error: Error, reason: String, ffmpegMissing: () -> Bool) -> DownloadComponentRepair? {
        if let failure = error.moongateFailure {
            return repair(for: failure, ffmpegMissing: ffmpegMissing)
        }
        if case .binaryNotFound(let name)? = error.legacyMoongateError {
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
        if let problem = issue.componentProblem { return repair(for: problem) }
        if let failure = issue.failure { return repair(for: failure, ffmpegMissing: ffmpegMissing) }
        return repair(
            kind: issue.kind,
            text: [issue.reason, issue.detail ?? ""].joined(separator: " "),
            ffmpegMissing: ffmpegMissing
        )
    }
}

/// Preparing failed and there was no Homebrew/PATH copy to fall back on.
struct ComponentPreparationFailed: Error, Equatable, Sendable {
    let reason: String

    /// The sanitized cause, safe to show (no paths, tokens or query strings).
    var shownReason: String { LinkFailureClassifier.sanitizedReason(reason) }

    /// The queue's failure text: the marker sentence (it keeps the components fix action and
    /// is recognised as `ComponentProblem.preparation`) followed by the cause.
    var queueReason: String {
        let marker = CoreL10n.t(L.Components.preparationFailed)
        return shownReason.isEmpty ? marker : marker + " " + shownReason
    }

    /// The same failure, classified where it happened. `Failure` redacts the detail.
    var classified: MoongateCore.Failure {
        MoongateCore.Failure(
            kind: .componentMissing, stage: .prepareComponents, component: .preparation, detail: reason
        )
    }
}

/// What a repair did, as far as retrying is concerned.
enum ComponentRepairOutcome: Equatable, Sendable {
    /// Something was installed or updated.
    case changed
    /// Already the latest: nothing changed now, though it may have changed meanwhile.
    case unchanged
    /// The update failed, or every component is an environment override the app never replaces.
    case failed
    /// The caller stopped waiting (its task was cancelled). The repair itself goes on.
    case cancelled

    /// The person asked for this repair: try once more unless it could not have helped.
    var allowsRequestedRetry: Bool { self == .changed || self == .unchanged }

    static func of(_ outcomes: [ComponentUpdateOutcome]) -> ComponentRepairOutcome {
        var sawChange = false
        var sawFailure = false
        var allOverridden = !outcomes.isEmpty
        for outcome in outcomes {
            switch outcome {
            case .installed, .updated:
                sawChange = true
                allOverridden = false
            case .failed:
                sawFailure = true
                allOverridden = false
            case .overriddenByEnvironment:
                break
            case .alreadyCurrent, .notDue:
                allOverridden = false
            }
        }
        if sawChange { return .changed }
        if sawFailure || allOverridden { return .failed }
        return .unchanged
    }
}

/// Waits for a shared task's value but gives up as soon as the waiting task is cancelled; the
/// shared task keeps running for everyone else.
private final class CancellableWait<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value?, Never>?
    private var early: Value??
    private var finished = false

    static func value(of task: Task<Value, Never>) async -> Value? {
        let wait = CancellableWait<Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                wait.install(continuation)
                Task { wait.resume(await task.value) }
            }
        } onCancel: {
            wait.resume(nil)
        }
    }

    private func install(_ continuation: CheckedContinuation<Value?, Never>) {
        lock.lock()
        if let early {
            finished = true
            lock.unlock()
            continuation.resume(returning: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    private func resume(_ value: Value?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        guard let continuation else {
            if early == nil { early = .some(value) }
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: value)
    }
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
    /// Where any ffmpeg (from Homebrew) is, or nil when there is none. Enough to merge
    /// downloaded streams; not necessarily able to burn subtitles.
    private(set) var ffmpegLocation: ComponentLocator.Location?
    /// The ffmpeg able to burn subtitles (libass), found the same way as `DependencySetup` and
    /// the burner; nil when there is none.
    private(set) var subtitleRendererFFmpegPath: String?
    private(set) var hasLoadedStatuses = false
    /// Both ffmpeg lookups ran at least once.
    private(set) var hasProbedFFmpeg = false
    /// A first-use preparation or a failure-driven update that cards and queue items wait on.
    private(set) var activity: Activity?
    private(set) var manualOperation: ManualOperation?
    private(set) var manualResults: [ManagedComponentID: ManualResult] = [:]

    var isEnabled: Bool { manager != nil }

    @ObservationIgnored private let manager: (any ComponentManaging)?
    @ObservationIgnored private let ffmpegProbe: @Sendable () -> ComponentLocator.Location?
    @ObservationIgnored private let subtitleRendererProbe: @Sendable () -> String?
    @ObservationIgnored private var preparation: (token: UUID, task: Task<Result<Void, ComponentPreparationFailed>, Never>)?
    @ObservationIgnored private var recovery: (repair: DownloadComponentRepair, token: UUID, task: Task<ComponentRepairOutcome, Never>)?
    @ObservationIgnored private var observers: [UUID: @MainActor (Activity) -> Void] = [:]
    @ObservationIgnored private var dailyCheck: Task<Bool, Never>?
    @ObservationIgnored private var dailyRepeat: Task<Void, Never>?
    /// Daily checks that ran in this launch.
    @ObservationIgnored private(set) var dailyCheckRuns = 0
    /// Set once yt-dlp and deno were made usable in this session (managed, overridden, or the
    /// Homebrew fallback after a failed install), so later downloads do not try again.
    @ObservationIgnored private(set) var isPrepared = false

    /// `manager == nil`: component management is off (tests that do not exercise it). Every
    /// operation is then a no-op and the UI hides the managed rows.
    init(
        manager: (any ComponentManaging)?,
        ffmpegProbe: @escaping @Sendable () -> ComponentLocator.Location? = { nil },
        subtitleRendererProbe: @escaping @Sendable () -> String? = { nil }
    ) {
        self.manager = manager
        self.ffmpegProbe = ffmpegProbe
        self.subtitleRendererProbe = subtitleRendererProbe
    }

    /// The real machine: `<support>/components`, GitHub releases, ffmpeg from Homebrew. The
    /// subtitle-capable ffmpeg is looked up exactly as `DependencySetup.check()` does.
    static func standard() -> ComponentService {
        ComponentService(
            manager: ComponentManager.standard(),
            ffmpegProbe: { ComponentLocator.standard.locate(.ffmpeg) },
            subtitleRendererProbe: { Self.subtitleRendererPath(in: DependencySetup.check()) }
        )
    }

    /// The burn-capable ffmpeg in a `DependencySetup` check, or nil.
    nonisolated static func subtitleRendererPath(in components: [DependencySetup.Component]) -> String? {
        guard let ffmpeg = components.first(where: { $0.id == "ffmpeg" }), ffmpeg.isInstalled else { return nil }
        return ffmpeg.installPath ?? ""
    }

    /// Off: nothing is prepared or updated.
    static var disabled: ComponentService { ComponentService(manager: nil) }

    func status(of id: ManagedComponentID) -> ManagedComponentStatus? {
        statuses.first { $0.component == id }
    }

    /// No ffmpeg at all, so downloaded streams cannot be merged. Known only once probed.
    var ffmpegMissing: Bool { hasProbedFFmpeg && ffmpegLocation == nil }

    /// No ffmpeg able to burn subtitles (a plain Homebrew ffmpeg does not count).
    var subtitleRendererMissing: Bool { hasProbedFFmpeg && subtitleRendererFFmpegPath == nil }

    /// `ffmpegMissing`, looking right now when nothing was probed yet.
    func isMergingFFmpegMissing() -> Bool {
        hasProbedFFmpeg ? ffmpegLocation == nil : ffmpegProbe() == nil
    }

    /// What the version of each managed component is right now, as far as the statuses know.
    /// Compared before and after a failure to see whether a component changed meanwhile.
    var versionStamp: [ManagedComponentID: String] {
        var stamp: [ManagedComponentID: String] = [:]
        for status in statuses {
            switch status.availability {
            case .managed(let version, let path): stamp[status.component] = "managed:\(version ?? "?"):\(path)"
            case .external(let path, _): stamp[status.component] = "external:\(path)"
            case .missing: stamp[status.component] = "missing"
            }
        }
        return stamp
    }

    // MARK: Status

    func refreshStatuses() async {
        guard let manager else { return }
        async let ffmpeg: Void = refreshFFmpeg()
        statuses = await manager.statuses()
        await ffmpeg
        hasLoadedStatuses = true
    }

    /// Looks for both ffmpegs (any, and one able to burn subtitles). Never installs anything.
    func refreshFFmpeg() async {
        let probe = ffmpegProbe
        let rendererProbe = subtitleRendererProbe
        async let merging = Task.detached(priority: .utility) { probe() }.value
        async let renderer = Task.detached(priority: .utility) { rendererProbe() }.value
        ffmpegLocation = await merging
        subtitleRendererFFmpegPath = await renderer
        hasProbedFFmpeg = true
    }

    // MARK: First use

    /// Makes sure yt-dlp and deno are usable before a link is read or a download starts.
    /// Returns at once when that was already done in this session. While an install runs,
    /// `onActivity` receives progress; concurrent callers wait on the same preparation.
    /// Throws `ComponentPreparationFailed` only when there is no copy at all to fall back on,
    /// and `CancellationError` when the calling task is cancelled while it waits: the shared
    /// preparation keeps running for everyone else.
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
            task = preparation.task
        } else {
            let order = ManagedComponentID.allCases
            let relay = progressRelay(purpose: .preparing, order: order)
            let token = UUID()
            task = Task { [weak self] in
                let result: Result<Void, ComponentPreparationFailed>
                do {
                    _ = try await manager.ensureReady(components: order, progress: relay)
                    result = .success(())
                } catch {
                    result = .failure(ComponentPreparationFailed(reason: Self.describe(error)))
                }
                await self?.finishPreparation(token, result: result)
                return result
            }
            preparation = (token, task)
        }
        guard let result = await CancellableWait.value(of: task) else { throw CancellationError() }
        if case .failure(let failure) = result { throw failure }
    }

    /// Runs inside the shared preparation, so it happens once whoever is still waiting.
    private func finishPreparation(_ token: UUID, result: Result<Void, ComponentPreparationFailed>) async {
        guard preparation?.token == token else { return }
        preparation = nil
        if activity?.purpose == .preparing { activity = nil }
        if case .success = result { isPrepared = true }
        await refreshStatuses()
    }

    // MARK: After a failure

    /// Runs the repair for a failed read or download. Returns true when something was actually
    /// installed or updated. `.homebrewSheet` is never run here. See `repairOutcome`.
    @discardableResult
    func repair(_ repair: DownloadComponentRepair, onActivity: (@MainActor (Activity) -> Void)? = nil) async -> Bool {
        await repairOutcome(repair, onActivity: onActivity) == .changed
    }

    /// Runs the repair for a failed read or download and says what it did, so the caller can
    /// decide whether to retry: the automatic repair retries only on `.changed`, a repair the
    /// person asked for also on `.unchanged` (`allowsRequestedRetry`). `.homebrewSheet` is never
    /// run here. Concurrent requests for the same repair share one run; a caller whose task is
    /// cancelled stops waiting (`.cancelled`) while the shared run goes on.
    func repairOutcome(
        _ repair: DownloadComponentRepair,
        onActivity: (@MainActor (Activity) -> Void)? = nil
    ) async -> ComponentRepairOutcome {
        guard let manager, repair.isAutomatic else { return .failed }
        let observer = UUID()
        if let onActivity {
            observers[observer] = onActivity
            if let activity, activity.purpose == .updating { onActivity(activity) }
        }
        defer { observers[observer] = nil }

        let task: Task<ComponentRepairOutcome, Never>
        if let recovery, recovery.repair == repair {
            task = recovery.task
        } else {
            let token = UUID()
            switch repair {
            case .update(let kind):
                let order = ComponentUpdatePolicy.componentsToUpdateNow(for: kind)
                let relay = progressRelay(purpose: .updating, order: order)
                activity = Activity(purpose: .updating, component: order.first, fraction: nil)
                task = Task { [weak self] in
                    let outcomes = await manager.updateNow(after: kind, progress: relay)
                    let outcome = ComponentRepairOutcome.of(Array(outcomes.values))
                    await self?.finishRepair(token, repair: repair, outcome: outcome)
                    return outcome
                }
            case .install:
                // A missing yt-dlp: forget an earlier preparation and install again.
                isPrepared = false
                let order = ManagedComponentID.allCases
                let relay = progressRelay(purpose: .updating, order: order)
                activity = Activity(purpose: .updating, component: order.first, fraction: nil)
                task = Task { [weak self] in
                    let outcome: ComponentRepairOutcome
                    do {
                        let ready = try await manager.ensureReady(components: order, progress: relay)
                        outcome = ready[.ytDlp] != nil ? .changed : .failed
                    } catch {
                        outcome = .failed
                    }
                    await self?.finishRepair(token, repair: repair, outcome: outcome)
                    return outcome
                }
            case .homebrewSheet:
                return .failed
            }
            recovery = (repair, token, task)
        }
        return await CancellableWait.value(of: task) ?? .cancelled
    }

    /// Runs inside the shared repair, so it happens once whoever is still waiting.
    private func finishRepair(_ token: UUID, repair: DownloadComponentRepair, outcome: ComponentRepairOutcome) async {
        guard recovery?.token == token else { return }
        recovery = nil
        if activity?.purpose == .updating { activity = nil }
        if repair == .install, outcome == .changed { isPrepared = true }
        await refreshStatuses()
    }

    // MARK: Daily freshness

    /// Some time after launch, and only once nothing is running, checks managed components
    /// for a new release (at most once per 24 h each, enforced by the manager). Never
    /// interrupts a task: while `isIdle` is false it waits and asks again. Silent: results
    /// only refresh the statuses. The app keeps running without windows, so after each check
    /// it waits `interval` (about a day), then for idle again, and checks again.
    /// The returned task finishes after the first check: true when it ran.
    @discardableResult
    func scheduleDailyCheck(
        after delay: Duration = .seconds(20),
        pollInterval: Duration = .seconds(30),
        repeatEvery interval: Duration = .seconds(24 * 60 * 60),
        isIdle: @escaping @MainActor () -> Bool
    ) -> Task<Bool, Never> {
        if let dailyCheck { return dailyCheck }
        let first = Task { [weak self] () -> Bool in
            guard let self else { return false }
            return await self.runDailyCheck(after: delay, pollInterval: pollInterval, isIdle: isIdle)
        }
        dailyCheck = first
        dailyRepeat = Task { [weak self] in
            guard await first.value else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                guard await self.runDailyCheck(after: .zero, pollInterval: pollInterval, isIdle: isIdle) else { return }
            }
        }
        return first
    }

    private func runDailyCheck(
        after delay: Duration,
        pollInterval: Duration,
        isIdle: @MainActor () -> Bool
    ) async -> Bool {
        if delay > .zero { try? await Task.sleep(for: delay) }
        while !Task.isCancelled {
            if isIdle(), preparation == nil, recovery == nil, manualOperation == nil { break }
            try? await Task.sleep(for: pollInterval)
        }
        guard !Task.isCancelled, let manager else { return false }
        _ = await manager.updateIfDue(progress: { _ in })
        dailyCheckRuns += 1
        await refreshStatuses()
        return true
    }

    func cancelDailyCheck() {
        dailyCheck?.cancel()
        dailyRepeat?.cancel()
        dailyCheck = nil
        dailyRepeat = nil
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
