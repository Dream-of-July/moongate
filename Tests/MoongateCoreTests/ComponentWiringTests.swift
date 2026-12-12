import XCTest
@testable import Moongate
@testable import MoongateCore
import MoongateMobileCore

/// How the app wires the managed download components (yt-dlp, deno) into reading links,
/// downloading, the fix actions, the daily check and Settings. Everything runs against a fake
/// manager: no test touches the components directory, Homebrew or the network.
@MainActor
final class ComponentWiringTests: XCTestCase {
    private let link = "https://www.youtube.com/watch?v=abc"
    private let outdatedReason = "下载组件版本过旧，解不开网站现在的播放器校验。请更新下载组件后重试。"

    // MARK: First use

    func testTheFirstReadWaitsForPreparationWithProgressThenReads() async throws {
        let manager = FakeComponentManager()
        manager.holdsEnsureReady = true
        let service = ComponentService(manager: manager, ffmpegProbe: { Self.ffmpeg })
        var reads: [String] = []
        let adds = AddQueue(
            submit: { link, _ in reads.append(link); return NewDownloadResult(startedCount: 1) },
            isBusy: { false }, cancelCurrent: {}, components: service
        )

        adds.add([link], configuration: QueuedProcessingConfiguration())
        try await waitUntil { manager.heldEnsureReadyCount == 1 }
        XCTAssertEqual(adds.entries.first?.state, .preparingComponents)
        XCTAssertTrue(reads.isEmpty, "Nothing is read before yt-dlp and deno are ready")

        manager.reportProgress(ComponentInstallProgress(component: .ytDlp, phase: .downloading, fraction: 0.5))
        try await waitUntil { service.activity?.fraction != nil }
        XCTAssertEqual(service.activity?.purpose, .preparing)
        XCTAssertEqual(service.activity?.line(), "正在准备下载组件… 25%")

        manager.releaseEnsureReady()
        await adds.waitUntilIdle()
        XCTAssertEqual(reads, [link])
        XCTAssertTrue(adds.entries.isEmpty)
        XCTAssertNil(service.activity)
        XCTAssertTrue(service.isPrepared)

        // Prepared once per session: the next link is read straight away.
        adds.add(["https://www.youtube.com/watch?v=def"], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        XCTAssertEqual(manager.ensureReadyCount, 1)
        XCTAssertEqual(reads.count, 2)
    }

    func testAFailedPreparationIsTheExistingMissingComponentsFailure() async throws {
        let manager = FakeComponentManager()
        manager.ensureReadyError = MoongateError.downloadFailed("no network")
        let service = ComponentService(manager: manager)
        var reads = 0
        let adds = AddQueue(
            submit: { _, _ in reads += 1; return NewDownloadResult(startedCount: 1) },
            isBusy: { false }, cancelCurrent: {}, components: service
        )

        adds.add([link], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()

        let failure = try XCTUnwrap(adds.entries.first?.failure)
        XCTAssertEqual(failure.kind, .componentMissing)
        XCTAssertEqual(failure.recovery, .components)
        XCTAssertEqual(failure.reason, CoreL10n.t(L.Download.failureComponentsNeeded))
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(service.isPrepared)
    }

    func testConcurrentRequestsShareOnePreparation() async throws {
        let manager = FakeComponentManager()
        manager.holdsEnsureReady = true
        let service = ComponentService(manager: manager)

        let first = Task { try await service.prepareForDownload() }
        let second = Task { try await service.prepareForDownload() }
        try await waitUntil { manager.heldEnsureReadyCount == 1 }
        for _ in 0..<5 { await Task.yield() }
        manager.releaseEnsureReady()
        try await first.value
        try await second.value

        XCTAssertEqual(manager.ensureReadyCount, 1)
        XCTAssertEqual(manager.ensureReadyComponents.first, [.ytDlp, .deno])
        XCTAssertTrue(service.isPrepared)
    }

    func testTheQueuePreparesBeforeDownloadingAndFailsWithTheMissingMarker() async throws {
        let manager = FakeComponentManager()
        manager.ensureReadyError = MoongateError.downloadFailed("offline")
        let engine = ScriptedDownloadEngine(results: [.success])
        let queue = QueueManager(engine: engine)
        queue.components = ComponentService(manager: manager)

        let id = queue.enqueue(info: videoInfo(), request: request(), chineseMode: .off, settings: AppSettings())
        let reason = try await failureReason(of: id, in: queue)

        XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: reason), .componentMissing,
                       "The failure keeps the components fix action")
        let downloads = await engine.callCount
        XCTAssertEqual(downloads, 0)
        XCTAssertEqual(manager.ensureReadyCount, 1)
    }

    // MARK: Daily check

    func testTheDailyCheckWaitsWhileATaskRunsAndIsSilent() async throws {
        let manager = FakeComponentManager()
        let service = ComponentService(manager: manager)
        var idle = false

        let check = service.scheduleDailyCheck(after: .zero, pollInterval: .milliseconds(5)) { idle }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(manager.updateIfDueCount, 0, "Never while a task runs")

        idle = true
        let ran = await check.value
        XCTAssertTrue(ran)
        XCTAssertEqual(manager.updateIfDueCount, 1)
        XCTAssertNil(service.activity, "No UI")
        XCTAssertTrue(service.hasLoadedStatuses)
        XCTAssertTrue(service.scheduleDailyCheck(after: .zero) { true } == check, "Scheduled once per launch")
    }

    func testADraftThatWasNeverStartedIsNotRunningWork() throws {
        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        XCTAssertFalse(model.hasRunningWork)
        _ = model.queue.enqueue(
            info: videoInfo(), request: request(), chineseMode: .off, settings: AppSettings(), startImmediately: false
        )
        XCTAssertFalse(model.hasRunningWork, "A queued item that was never started is not work")
    }

    // MARK: Outdated or missing runtime: update and retry once

    func testAnOutdatedReadUpdatesAndRetriesExactlyOnce() async throws {
        let manager = FakeComponentManager()
        manager.updateNowOutcome = [.ytDlp: .updated(from: "2026.11.01", to: "2026.12.06"), .deno: .alreadyCurrent(version: "2.5.0")]
        let service = ComponentService(manager: manager)
        var reads = 0
        let adds = AddQueue(
            submit: { link, _ in
                reads += 1
                return reads == 1 ? NewDownloadResult(issues: [self.issue(link, .componentOutdated)]) : NewDownloadResult(startedCount: 1)
            },
            isBusy: { false }, cancelCurrent: {}, components: service
        )

        adds.add([link], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()

        XCTAssertEqual(manager.updateNowKinds, [.outdatedDownloader])
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(adds.entries.isEmpty)
    }

    func testAnUpdateThatDidNotHelpIsNotRetriedAgain() async throws {
        let manager = FakeComponentManager()
        manager.updateNowOutcome = [.ytDlp: .updated(from: "a", to: "b")]
        let service = ComponentService(manager: manager)
        var reads = 0
        let adds = AddQueue(
            submit: { link, _ in reads += 1; return NewDownloadResult(issues: [self.issue(link, .componentOutdated)]) },
            isBusy: { false }, cancelCurrent: {}, components: service
        )

        adds.add([link], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()

        XCTAssertEqual(reads, 2, "One retry after the update, no more")
        XCTAssertEqual(manager.updateNowKinds.count, 1)
        XCTAssertEqual(adds.entries.first?.failure?.kind, .componentOutdated)
    }

    func testNothingChangedMeansNoRetry() async throws {
        let manager = FakeComponentManager()
        manager.updateNowOutcome = [.ytDlp: .alreadyCurrent(version: "b"), .deno: .alreadyCurrent(version: "2")]
        let service = ComponentService(manager: manager)
        var reads = 0
        let adds = AddQueue(
            submit: { link, _ in reads += 1; return NewDownloadResult(issues: [self.issue(link, .componentOutdated)]) },
            isBusy: { false }, cancelCurrent: {}, components: service
        )

        adds.add([link], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()

        XCTAssertEqual(reads, 1)
        XCTAssertEqual(manager.updateNowKinds, [.outdatedDownloader])
        XCTAssertEqual(adds.entries.first?.failure?.kind, .componentOutdated, "The card keeps its fix action")
    }

    func testAMissingRuntimeUpdatesOnlyTheRuntimeAndShowsUpdating() async throws {
        let manager = FakeComponentManager()
        manager.holdsUpdateNow = true
        manager.updateNowOutcome = [.deno: .installed(version: "2.5.0")]
        let service = ComponentService(manager: manager)
        var reads = 0
        let adds = AddQueue(
            submit: { link, _ in
                reads += 1
                return reads == 1
                    ? NewDownloadResult(issues: [self.issue(link, .componentMissing, detail: "缺少脚本运行时（deno）")])
                    : NewDownloadResult(startedCount: 1)
            },
            isBusy: { false }, cancelCurrent: {}, components: service
        )

        adds.add([link], configuration: QueuedProcessingConfiguration())
        try await waitUntil { manager.heldUpdateNowCount == 1 }
        XCTAssertEqual(adds.entries.first?.state, .updatingComponents)
        XCTAssertEqual(service.activity?.line(), "正在更新下载组件…")
        manager.releaseUpdateNow()
        await adds.waitUntilIdle()

        XCTAssertEqual(manager.updateNowKinds, [.missingScriptRuntime])
        XCTAssertEqual(reads, 2)
    }

    func testAnOutdatedDownloadUpdatesAndDownloadsExactlyOnceMore() async throws {
        let manager = FakeComponentManager()
        manager.updateNowOutcome = [.ytDlp: .updated(from: "a", to: "b")]
        let engine = ScriptedDownloadEngine(results: [.failure(outdatedReason), .failure(outdatedReason), .failure(outdatedReason)])
        let queue = QueueManager(engine: engine)
        queue.components = ComponentService(manager: manager)

        let id = queue.enqueue(info: videoInfo(), request: request(), chineseMode: .off, settings: AppSettings())
        let reason = try await failureReason(of: id, in: queue)

        let downloads = await engine.callCount
        XCTAssertEqual(downloads, 2, "One download more after the update, not a loop")
        XCTAssertEqual(manager.updateNowKinds, [.outdatedDownloader])
        XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: reason), .componentOutdated)
    }

    func testAQueuedDownloadIsNotRetriedWhenTheUpdateChangedNothingButItsFixActionTriesAgain() async throws {
        let manager = FakeComponentManager()
        manager.updateNowOutcome = [.ytDlp: .alreadyCurrent(version: "b")]
        let engine = ScriptedDownloadEngine(results: [.failure(outdatedReason), .success])
        let queue = QueueManager(engine: engine)
        queue.components = ComponentService(manager: manager)

        let id = queue.enqueue(info: videoInfo(), request: request(), chineseMode: .off, settings: AppSettings())
        _ = try await failureReason(of: id, in: queue)
        var downloads = await engine.callCount
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(manager.updateNowKinds.count, 1)
        XCTAssertEqual(queue.componentRepair(for: id), .update(.outdatedDownloader))

        // A new release came out; the person uses the fix action.
        manager.updateNowOutcome = [.ytDlp: .updated(from: "b", to: "c")]
        XCTAssertTrue(queue.retryRepairingComponents(id, repair: .update(.outdatedDownloader)))
        try await waitUntil { manager.updateNowKinds.count == 2 }
        for _ in 0..<50 {
            downloads = await engine.callCount
            if downloads == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(downloads, 2, "The update ran on the item, then it downloaded again")
    }

    // MARK: Fix routing

    func testAComponentFixOnACardRunsTheAppsRepairNotTheSheet() async throws {
        let manager = FakeComponentManager()
        manager.updateNowOutcome = [.ytDlp: .updated(from: "a", to: "b")]
        let service = ComponentService(manager: manager, ffmpegProbe: { Self.ffmpeg })
        await service.refreshStatuses()
        let model = ViewModel(updater: UpdateService(startsUpdater: false), components: service)
        var outdated = true
        var reads = 0
        let adds = AddQueue(
            submit: { link, _ in
                reads += 1
                return outdated ? NewDownloadResult(issues: [self.issue(link, .componentOutdated)]) : NewDownloadResult(startedCount: 1)
            },
            isBusy: { false }, cancelCurrent: {}, components: service
        )
        adds.add([link], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        // The automatic update ran once and did not help.
        XCTAssertEqual(reads, 2)
        let entry = try XCTUnwrap(adds.entries.first)

        outdated = false
        PendingAddFix.perform(try XCTUnwrap(entry.failure), entryID: entry.id, adds: adds, model: model)
        XCTAssertFalse(model.showDependencySetup, "yt-dlp is the app's to update")
        try await waitUntil { manager.updateNowKinds.count == 2 }
        try await waitUntil { adds.entries.isEmpty }
        XCTAssertEqual(reads, 3)
    }

    func testAMissingFfmpegOpensTheHomebrewSheet() async throws {
        let manager = FakeComponentManager()
        let service = ComponentService(manager: manager, ffmpegProbe: { nil })
        await service.refreshStatuses()
        let model = ViewModel(updater: UpdateService(startsUpdater: false), components: service)
        let adds = AddQueue(
            submit: { link, _ in NewDownloadResult(issues: [self.issue(link, .componentMissing, reason: "缺少下载组件 ffmpeg。")]) },
            isBusy: { false }, cancelCurrent: {}, components: service
        )
        adds.add([link], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        let entry = try XCTUnwrap(adds.entries.first)

        PendingAddFix.perform(try XCTUnwrap(entry.failure), entryID: entry.id, adds: adds, model: model)
        XCTAssertTrue(model.showDependencySetup)
        XCTAssertTrue(manager.updateNowKinds.isEmpty)
    }

    func testALibraryTaskWithoutAnAppRepairOpensTheSheet() {
        let model = ViewModel(updater: UpdateService(startsUpdater: false), components: ComponentService(manager: FakeComponentManager()))
        model.repairComponents(forQueueItem: UUID())
        XCTAssertTrue(model.showDependencySetup)
    }

    func testSeveralCardsShareTheRepairThatCoversThemAll() {
        XCTAssertEqual(DownloadComponentRepair.covering([.update(.missingScriptRuntime), .install]), .install)
        XCTAssertEqual(DownloadComponentRepair.covering([.install, .update(.outdatedDownloader)]), .update(.outdatedDownloader))
        XCTAssertEqual(DownloadComponentRepair.covering([.update(.missingScriptRuntime)]), .update(.missingScriptRuntime))
        XCTAssertNil(DownloadComponentRepair.covering([.homebrewSheet]))
    }

    // MARK: Welcome page retired

    func testFirstLaunchMarksTheWelcomeDoneWithoutRewritingDefaults() throws {
        let fresh = AppSettings()
        let marked = try XCTUnwrap(ViewModel.markingWelcomeCompleted(fresh))
        XCTAssertTrue(marked.onboardingCompleted)
        var expected = fresh
        expected.onboardingCompleted = true
        XCTAssertEqual(marked, expected, "Only the flag changes")
        XCTAssertNil(ViewModel.markingWelcomeCompleted(marked), "Already done: nothing is written")

        var legacy = AppSettings()
        legacy.aiAuthToken = "plaintext"
        XCTAssertNil(ViewModel.markingWelcomeCompleted(legacy),
                     "Plaintext tokens wait for their migration; writing now would drop them")

        // The defaults the welcome page used to offer are sensible without it.
        XCTAssertEqual(fresh.translationTargetLanguage, "zh-Hans")
        XCTAssertNil(fresh.lastSubtitleMode, "The add popover falls back to its own default")
    }

    func testTheLaunchWriteKeepsSettingsAndNeverWritesTokens() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-welcome-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("settings.json")
        var settings = AppSettings()
        settings.onboardingCompleted = true
        settings.translationTargetLanguage = "ja"
        settings.aiAuthToken = "should-not-be-written"

        try settings.saveExcludingCredentials(supportDirectory: directory, settingsFileURL: file)

        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("should-not-be-written"))
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(text.utf8))
        XCTAssertTrue(decoded.onboardingCompleted)
        XCTAssertEqual(decoded.translationTargetLanguage, "ja")
    }

    // MARK: Settings rows

    func testComponentRowsShowSourceVersionAndWhatCanBeDone() {
        let checked = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = DownloadComponentRowState.rows(
            statuses: [
                ManagedComponentStatus(
                    component: .ytDlp, availability: .managed(version: "2026.12.06", path: "/c/bin/yt-dlp"),
                    previousVersion: "2026.11.01", lastCheckedAt: checked
                ),
                ManagedComponentStatus(
                    component: .deno, availability: .external(path: "/x/deno", source: .environmentOverride),
                    previousVersion: nil, lastCheckedAt: nil
                ),
            ],
            ffmpeg: ComponentLocator.Location(path: "/opt/homebrew/bin/ffmpeg", source: .homebrew)
        )

        XCTAssertEqual(rows.map(\.id), ["yt-dlp", "deno", "ffmpeg"])
        XCTAssertEqual(rows[0].sourceKey, L.Components.sourceManaged)
        XCTAssertEqual(rows[0].version, "2026.12.06")
        XCTAssertEqual(rows[0].lastCheckedAt, checked)
        XCTAssertTrue(rows[0].canCheckNow)
        XCTAssertTrue(rows[0].canRollBack)
        XCTAssertEqual(rows[1].sourceKey, L.Components.sourceEnvironment)
        XCTAssertFalse(rows[1].canCheckNow, "An environment override is never replaced")
        XCTAssertFalse(rows[1].canRollBack)
        XCTAssertEqual(rows[2].sourceKey, L.Components.sourceHomebrew)
        XCTAssertFalse(rows[2].canCheckNow, "ffmpeg stays with Homebrew")

        let empty = DownloadComponentRowState.rows(statuses: [], ffmpeg: nil)
        XCTAssertEqual(empty.map(\.sourceKey), Array(repeating: L.Components.notInstalled, count: 3))
        XCTAssertTrue(empty[0].canCheckNow, "A missing managed component can be installed from its row")
        XCTAssertFalse(empty[0].canRollBack)

        let homebrewYtDlp = DownloadComponentRowState.rows(
            statuses: [ManagedComponentStatus(
                component: .ytDlp, availability: .external(path: "/opt/homebrew/bin/yt-dlp", source: .homebrew),
                previousVersion: nil, lastCheckedAt: nil
            )],
            ffmpeg: nil
        )
        XCTAssertEqual(homebrewYtDlp[0].sourceKey, L.Components.sourceHomebrew)
    }

    func testAnUnreadableOrSetAsideRecordGetsOneLine() {
        func status(unreadable: Bool = false, setAside: String? = nil) -> ManagedComponentStatus {
            ManagedComponentStatus(
                component: .ytDlp, availability: .missing, previousVersion: nil, lastCheckedAt: nil,
                manifestUnreadable: unreadable, setAsideManifestPath: setAside
            )
        }
        XCTAssertNil(DownloadComponentRowState.manifestNoticeKey(statuses: [status()]))
        XCTAssertEqual(DownloadComponentRowState.manifestNoticeKey(statuses: [status(unreadable: true)]),
                       L.Components.manifestUnreadable)
        XCTAssertEqual(DownloadComponentRowState.manifestNoticeKey(statuses: [status(setAside: "/c/manifest.json.unreadable-1")]),
                       L.Components.manifestSetAside)
    }

    func testCheckNowAndRollBackKeepAResultLine() async {
        let manager = FakeComponentManager()
        manager.forceUpdateOutcome = .updated(from: "2026.11.01", to: "2026.12.06")
        let service = ComponentService(manager: manager)

        await service.checkNow(.ytDlp)
        XCTAssertEqual(service.manualResults[.ytDlp], .updated(from: "2026.11.01", to: "2026.12.06"))
        XCTAssertNil(service.manualOperation)
        XCTAssertEqual(manager.forceUpdateIDs, [.ytDlp])

        manager.forceUpdateOutcome = .overriddenByEnvironment(path: "/x")
        await service.checkNow(.deno)
        XCTAssertEqual(service.manualResults[.deno], .overridden)

        await service.rollBack(.ytDlp)
        XCTAssertEqual(service.manualResults[.ytDlp], .rolledBack(to: "2026.11.01"))

        manager.rollbackError = MoongateError.downloadFailed("no previous copy")
        await service.rollBack(.deno)
        if case .failed = service.manualResults[.deno] {} else { XCTFail("A failed rollback says so") }
        XCTAssertTrue(service.manualResults[.deno]?.isFailure == true)
    }

    func testDisabledComponentManagementDoesNothing() async throws {
        let service = ComponentService.disabled
        try await service.prepareForDownload()
        let changed = await service.repair(.update(.outdatedDownloader))
        XCTAssertFalse(changed)
        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(service.isPrepared)
    }

    // MARK: Helpers

    nonisolated private static let ffmpeg = ComponentLocator.Location(path: "/opt/homebrew/bin/ffmpeg", source: .homebrew)

    private func issue(
        _ link: String,
        _ kind: LinkFailureKind,
        reason: String = "r",
        detail: String? = nil
    ) -> NewDownloadIssue {
        NewDownloadIssue(url: link, host: "youtube.com", reason: reason, detail: detail,
                         kind: kind, recovery: .components, keepsLink: true)
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out", file: file, line: line)
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func failureReason(of id: UUID, in queue: QueueManager) async throws -> String {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if case .failed(let reason)? = queue.items.first(where: { $0.id == id })?.stage { return reason }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("The item did not fail: \(String(describing: queue.items.first(where: { $0.id == id })?.stage))")
        return ""
    }

    private func videoInfo() -> VideoInfo {
        VideoInfo(
            sourceURL: link, videoID: "component-wiring", title: "Component wiring",
            durationText: nil, thumbnailURL: nil, uploader: nil,
            formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
        )
    }

    private func request() -> DownloadRequest {
        DownloadRequest(
            url: link, videoID: "component-wiring", formatID: "best",
            subtitleLangs: [], autoSubtitleLangs: [],
            destinationDirectory: FileManager.default.temporaryDirectory
        )
    }
}

// MARK: - Fakes

/// Records what was asked; never touches disk or network. ensureReady / updateNow can be held
/// open to observe the waiting state.
final class FakeComponentManager: ComponentManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var _ensureReadyComponents: [[ManagedComponentID]] = []
    private var _updateNowKinds: [ComponentFailureKind] = []
    private var _updateIfDueCount = 0
    private var _forceUpdateIDs: [ManagedComponentID] = []
    private var ensureWaiters: [CheckedContinuation<Void, Never>] = []
    private var updateWaiters: [CheckedContinuation<Void, Never>] = []
    private var progressHandlers: [ComponentManager.ProgressHandler] = []

    var holdsEnsureReady = false
    var holdsUpdateNow = false
    var ensureReadyError: Error?
    var updateNowOutcome: [ManagedComponentID: ComponentUpdateOutcome] = [:]
    var forceUpdateOutcome: ComponentUpdateOutcome = .alreadyCurrent(version: "1")
    var rollbackError: Error?

    var ensureReadyComponents: [[ManagedComponentID]] { lock.withLock { _ensureReadyComponents } }
    var ensureReadyCount: Int { ensureReadyComponents.count }
    var heldEnsureReadyCount: Int { lock.withLock { ensureWaiters.count } }
    var heldUpdateNowCount: Int { lock.withLock { updateWaiters.count } }
    var updateNowKinds: [ComponentFailureKind] { lock.withLock { _updateNowKinds } }
    var updateIfDueCount: Int { lock.withLock { _updateIfDueCount } }
    var forceUpdateIDs: [ManagedComponentID] { lock.withLock { _forceUpdateIDs } }

    func reportProgress(_ progress: ComponentInstallProgress) {
        for handler in lock.withLock({ progressHandlers }) { handler(progress) }
    }

    func releaseEnsureReady() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holdsEnsureReady = false
            defer { ensureWaiters = [] }
            return ensureWaiters
        }
        waiters.forEach { $0.resume() }
    }

    func releaseUpdateNow() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holdsUpdateNow = false
            defer { updateWaiters = [] }
            return updateWaiters
        }
        waiters.forEach { $0.resume() }
    }

    func statuses() async -> [ManagedComponentStatus] {
        ManagedComponentID.allCases.map {
            ManagedComponentStatus(component: $0, availability: .managed(version: "1", path: "/c/bin/\($0.rawValue)"),
                                   previousVersion: nil, lastCheckedAt: nil)
        }
    }

    func ensureReady(
        components: [ManagedComponentID],
        progress: @escaping ComponentManager.ProgressHandler
    ) async throws -> [ManagedComponentID: ComponentLocator.Location] {
        let hold = lock.withLock { () -> Bool in
            _ensureReadyComponents.append(components)
            progressHandlers.append(progress)
            return holdsEnsureReady
        }
        if hold {
            await withCheckedContinuation { continuation in
                lock.withLock { ensureWaiters.append(continuation) }
            }
        }
        if let ensureReadyError { throw ensureReadyError }
        return Dictionary(uniqueKeysWithValues: components.map {
            ($0, ComponentLocator.Location(path: "/c/bin/\($0.rawValue)", source: .appManaged))
        })
    }

    func updateIfDue(progress: @escaping ComponentManager.ProgressHandler) async -> [ManagedComponentID: ComponentUpdateOutcome] {
        lock.withLock { _updateIfDueCount += 1 }
        return [:]
    }

    func updateNow(
        after kind: ComponentFailureKind,
        progress: @escaping ComponentManager.ProgressHandler
    ) async -> [ManagedComponentID: ComponentUpdateOutcome] {
        let hold = lock.withLock { () -> Bool in
            _updateNowKinds.append(kind)
            return holdsUpdateNow
        }
        if hold {
            await withCheckedContinuation { continuation in
                lock.withLock { updateWaiters.append(continuation) }
            }
        }
        return lock.withLock { updateNowOutcome }
    }

    func forceUpdate(
        _ id: ManagedComponentID,
        progress: @escaping ComponentManager.ProgressHandler
    ) async throws -> ComponentUpdateOutcome {
        lock.withLock { _forceUpdateIDs.append(id) }
        return forceUpdateOutcome
    }

    func rollback(_ id: ManagedComponentID) async throws -> ManagedComponentRecord {
        if let rollbackError { throw rollbackError }
        return ManagedComponentRecord(
            component: id, version: "2026.11.01", sha256: "a", assetSHA256: "b",
            sourceURL: URL(string: "https://example.invalid/asset")!, installedAt: Date()
        )
    }
}

/// Each download takes the next scripted result; the last one repeats.
private actor ScriptedDownloadEngine: DownloadEngine {
    enum Step: Sendable {
        case success
        case failure(String)
    }

    private let results: [Step]
    private(set) var callCount = 0

    init(results: [Step]) { self.results = results }

    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }

    func analyze(url: String) async throws -> VideoInfo {
        throw MoongateError.analyzeFailed("not used")
    }

    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        let step = results[min(callCount, results.count - 1)]
        callCount += 1
        switch step {
        case .success:
            return DownloadResult(files: [
                FileManager.default.temporaryDirectory.appendingPathComponent("component-wiring.mp4")
            ])
        case .failure(let reason):
            throw MoongateError.downloadFailed(reason)
        }
    }

    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }

    nonisolated func invalidateInfoCache(for url: String) {}
}
