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
        XCTAssertEqual(service.activity?.line(), CoreL10n.t(L.Components.preparing) + " 25%")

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

    /// Why the components sheet opened (to burn subtitles) is said in the sheet itself, not
    /// in the Settings notice bar; closing it forgets the reason. A failed save is another
    /// matter and stays.
    func testClosingTheComponentsSheetClearsOnlyItsOwnNotice() {
        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        model.dependencySetupIsForBurning = true
        model.showDependencySetup = true
        model.closeDependencySetup()
        XCTAssertFalse(model.showDependencySetup)
        XCTAssertFalse(model.dependencySetupIsForBurning)
        XCTAssertNil(model.settingsNotice, "the notice bar only ever says a save failed")

        model.settingsNotice = "save failed"
        model.dependencySetupIsForBurning = true
        model.showDependencySetup = true
        model.completeDependencySetup()
        XCTAssertFalse(model.dependencySetupIsForBurning)
        XCTAssertEqual(model.settingsNotice, "save failed")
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
                    ? NewDownloadResult(issues: [self.issue(link, .componentMissing, detail: "缺少脚本运行时（deno）", component: .deno)])
                    : NewDownloadResult(startedCount: 1)
            },
            isBusy: { false }, cancelCurrent: {}, components: service
        )

        adds.add([link], configuration: QueuedProcessingConfiguration())
        try await waitUntil { manager.heldUpdateNowCount == 1 }
        XCTAssertEqual(adds.entries.first?.state, .updatingComponents)
        XCTAssertEqual(service.activity?.line(), CoreL10n.t(L.Components.updating))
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
            submit: { link, _ in NewDownloadResult(issues: [self.issue(link, .componentMissing, reason: "缺少下载组件 ffmpeg。", component: .ffmpeg)]) },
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
        let previousStore = AppSettings.credentialStore
        let store = InMemoryCredentialStore()
        try store.set(AppSettings.aiTokenKey, "stored-ai-token")
        try store.set(AppSettings.translationTokenKey, "stored-translation-token")
        AppSettings.credentialStore = store
        defer { AppSettings.credentialStore = previousStore }

        // As at launch: loaded without credentials, so every token is empty.
        var settings = AppSettings()
        settings.onboardingCompleted = true
        settings.translationTargetLanguage = "ja"
        XCTAssertTrue(settings.aiAuthToken.isEmpty)
        XCTAssertTrue(settings.translationAuthToken.isEmpty)

        try settings.saveExcludingCredentials(supportDirectory: directory, settingsFileURL: file)

        XCTAssertEqual(store.get(AppSettings.aiTokenKey), "stored-ai-token", "Empty launch tokens are not removals")
        XCTAssertEqual(store.get(AppSettings.translationTokenKey), "stored-translation-token")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("stored-ai-token"))
        XCTAssertFalse(text.contains("stored-translation-token"))
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(text.utf8))
        XCTAssertTrue(decoded.onboardingCompleted)
        XCTAssertEqual(decoded.translationTargetLanguage, "ja")

        // The launch path's own writer behaves the same way: the store keeps both tokens.
        let secondFile = directory.appendingPathComponent("launch.json")
        try ViewModel.writeLaunchSettings(AppSettings(), supportDirectory: directory, settingsFileURL: secondFile)
        XCTAssertEqual(store.get(AppSettings.aiTokenKey), "stored-ai-token")
        XCTAssertEqual(store.get(AppSettings.translationTokenKey), "stored-translation-token")
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondFile.path))
    }

    func testTheLaunchPathWritesThroughTheCredentialFreeWriter() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-launch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("settings.json")
        let previousStore = AppSettings.credentialStore
        let store = InMemoryCredentialStore()
        try store.set(AppSettings.aiTokenKey, "stored-ai-token")
        try store.set(AppSettings.translationTokenKey, "stored-translation-token")
        AppSettings.credentialStore = store
        defer { AppSettings.credentialStore = previousStore }

        let language = CoreL10n.language
        defer { CoreL10n.setLanguage(language) }
        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        var written: [AppSettings] = []
        model.persistLaunchSettings = { settings in
            written.append(settings)
            try ViewModel.writeLaunchSettings(settings, supportDirectory: directory, settingsFileURL: file)
        }
        model.settings = AppSettings()
        model.markWelcomeCompletedIfNeeded()

        XCTAssertEqual(written.count, 1)
        XCTAssertTrue(model.settings.onboardingCompleted)
        XCTAssertEqual(store.get(AppSettings.aiTokenKey), "stored-ai-token")
        XCTAssertEqual(store.get(AppSettings.translationTokenKey), "stored-translation-token")
        model.markWelcomeCompletedIfNeeded()
        XCTAssertEqual(written.count, 1, "Written once")

        // The default writer is the credential-free one, never a full save().
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Sources/Moongate/ViewModel.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains(
            "var persistLaunchSettings: (AppSettings) throws -> Void = { try ViewModel.writeLaunchSettings($0) }"
        ))
        let writer = try XCTUnwrap(source.range(of: "nonisolated static func writeLaunchSettings("))
        let writerBody = source[writer.upperBound...].prefix(400)
        XCTAssertTrue(writerBody.contains("saveExcludingCredentials(supportDirectory:"))
        XCTAssertFalse(writerBody.contains(".save("))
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

    // MARK: Review fixes: ffmpeg routing

    func testABurnInFailureWithPlainFfmpegOpensTheFullSheetAndNeverFakesARepair() async throws {
        let manager = FakeComponentManager()
        // Plain Homebrew ffmpeg: merges, cannot burn subtitles.
        let service = ComponentService(manager: manager, ffmpegProbe: { Self.ffmpeg }, subtitleRendererProbe: { nil })
        await service.refreshStatuses()
        XCTAssertFalse(service.ffmpegMissing)
        XCTAssertTrue(service.subtitleRendererMissing)
        let model = ViewModel(updater: UpdateService(startsUpdater: false), components: service)
        var reads = 0
        let adds = AddQueue(
            submit: { link, _ in
                reads += 1
                return NewDownloadResult(issues: [self.issue(
                    link, .componentMissing,
                    reason: CoreL10n.t(L.Download.failureSubtitleComponentMissing),
                    problem: .subtitleRenderer
                )])
            },
            isBusy: { false }, cancelCurrent: {}, components: service
        )
        adds.add([link], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        let entry = try XCTUnwrap(adds.entries.first)

        XCTAssertEqual(reads, 1, "No automatic retry")
        XCTAssertEqual(manager.ensureReadyCount, 1, "Only the first-use preparation, no install posing as a fix")
        XCTAssertTrue(manager.updateNowKinds.isEmpty)
        XCTAssertEqual(DownloadComponentRepair.repair(for: try XCTUnwrap(entry.failure), ffmpegMissing: { false }), .homebrewSheet)

        PendingAddFix.perform(try XCTUnwrap(entry.failure), entryID: entry.id, adds: adds, model: model)
        XCTAssertTrue(model.showDependencySetup, "The ffmpeg-full sheet opens")
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(manager.ensureReadyCount, 1)
        XCTAssertNotEqual(adds.entries.first?.state, .updatingComponents, "Never 「正在更新下载组件…」 for ffmpeg")
    }

    /// The burn-in card is typed `.subtitleRenderer`, so it opens the sheet in every language
    /// even with an ffmpeg that can merge; so does a failure that names that component.
    func testTheSubtitleRendererFailureRoutesToTheSheetInEveryLanguage() {
        for language in ResolvedLanguage.allCases {
            let text = LocalizedStrings.string(L.Download.failureSubtitleComponentMissing, language: language)
            let issue = NewDownloadIssue(
                url: link, host: "youtube.com", reason: text, kind: .componentMissing,
                recovery: .components, keepsLink: true, componentProblem: .subtitleRenderer
            )
            XCTAssertEqual(DownloadComponentRepair.repair(for: issue, ffmpegMissing: { false }), .homebrewSheet, language.rawValue)
        }
        XCTAssertEqual(
            DownloadComponentRepair.repair(
                for: MoongateCore.Failure(kind: .componentMissing, component: .subtitleRenderer), ffmpegMissing: { false }
            ),
            .homebrewSheet
        )
        // A generic missing component with an ffmpeg that can merge is the app's install.
        XCTAssertEqual(
            DownloadComponentRepair.repair(for: MoongateCore.Failure(kind: .componentMissing), ffmpegMissing: { false }),
            .install
        )
    }

    func testTheSettingsFfmpegRowUsesOneConsistentCheck() async {
        XCTAssertEqual(FFmpegRowState.make(probed: false, merging: Self.ffmpeg, subtitleRendererPath: nil), .checking)

        let none = FFmpegRowState.make(probed: true, merging: nil, subtitleRendererPath: nil)
        XCTAssertEqual(none.sourceKey, L.Components.notInstalled)
        XCTAssertTrue(none.offersInstall)
        XCTAssertFalse(none.needsFullForBurning)

        let plain = FFmpegRowState.make(probed: true, merging: Self.ffmpeg, subtitleRendererPath: nil)
        XCTAssertEqual(plain.sourceKey, L.Components.sourceHomebrew, "Present, so 「来自 Homebrew」")
        XCTAssertTrue(plain.needsFullForBurning, "…and says burning needs ffmpeg-full")
        XCTAssertTrue(plain.offersInstall)

        let full = FFmpegRowState.make(
            probed: true, merging: Self.ffmpeg, subtitleRendererPath: "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg"
        )
        XCTAssertEqual(full.sourceKey, L.Components.sourceHomebrew)
        XCTAssertFalse(full.needsFullForBurning)
        XCTAssertFalse(full.offersInstall)

        // The row reads the service, which answers both questions from one refresh.
        let service = ComponentService(manager: nil, ffmpegProbe: { Self.ffmpeg }, subtitleRendererProbe: { nil })
        XCTAssertEqual(service.ffmpegRowState, .checking)
        await service.refreshFFmpeg()
        XCTAssertEqual(service.ffmpegRowState, plain)
        // Says what is needed in words; the install button knows the formula name.
        XCTAssertTrue(LocalizedStrings.string(L.Components.ffmpegCannotBurn, language: .zhHans).contains("完整版"))
    }

    // MARK: Review fixes: preparation failure

    func testAFailedPreparationCarriesItsCauseAndItsFixInstallsThenRetriesWithoutFfmpeg() async throws {
        let manager = FakeComponentManager()
        manager.ensureReadyError = MoongateError.downloadFailed("no network")
        let service = ComponentService(manager: manager, ffmpegProbe: { nil })
        await service.refreshStatuses()
        XCTAssertTrue(service.ffmpegMissing, "ffmpeg is absent, which a plain download does not need")
        var reads = 0
        let adds = AddQueue(
            submit: { _, _ in reads += 1; return NewDownloadResult(startedCount: 1) },
            isBusy: { false }, cancelCurrent: {}, components: service
        )
        adds.add([link], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()

        let entry = try XCTUnwrap(adds.entries.first)
        let failure = try XCTUnwrap(entry.failure)
        XCTAssertEqual(failure.reason, CoreL10n.t(L.Download.failureComponentsNeeded))
        XCTAssertTrue(failure.detail?.contains("no network") == true, "The cause is kept: \(failure.detail ?? "nil")")
        XCTAssertEqual(failure.componentProblem, .preparation)
        XCTAssertEqual(
            PendingAddFix.call(for: failure, entryID: entry.id, entries: adds.entries, ffmpegMissing: { true }),
            .repairComponents(.install, retrying: [entry.id]),
            "Retries the yt-dlp/deno install, not the ffmpeg sheet"
        )

        manager.ensureReadyError = nil
        let retried = await adds.repairComponents([entry.id], repair: .install)
        await adds.waitUntilIdle()
        XCTAssertTrue(retried)
        XCTAssertEqual(reads, 1, "Read once the install worked, ffmpeg or not")
        XCTAssertTrue(adds.entries.isEmpty)
        XCTAssertTrue(service.isPrepared)
    }

    func testAQueuedPreparationFailureKeepsItsCauseAndItsFixInstalls() async throws {
        let manager = FakeComponentManager()
        manager.ensureReadyError = MoongateError.downloadFailed("offline-cause")
        let engine = ScriptedDownloadEngine(results: [.success])
        let queue = QueueManager(engine: engine)
        let service = ComponentService(manager: manager, ffmpegProbe: { nil })
        await service.refreshStatuses()
        queue.components = service

        let id = queue.enqueue(info: videoInfo(), request: request(), chineseMode: .off, settings: AppSettings())
        let reason = try await failureReason(of: id, in: queue)
        XCTAssertTrue(reason.contains(CoreL10n.t(L.Components.preparationFailed)), "The marker phrase stays")
        XCTAssertTrue(reason.contains("offline-cause"), "The cause is kept: \(reason)")
        XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: reason), .componentMissing)
        let failure = try XCTUnwrap(queue.items.first { $0.id == id }?.failure)
        XCTAssertEqual(failure.kind, .componentMissing)
        XCTAssertEqual(failure.component, .preparation)
        XCTAssertEqual(failure.stage, .prepareComponents)
        XCTAssertEqual(queue.componentRepair(for: id), .install, "Not the ffmpeg sheet, though ffmpeg is absent")

        manager.ensureReadyError = nil
        XCTAssertTrue(queue.retryRepairingComponents(id, repair: .install))
        for _ in 0..<100 {
            if case .done? = queue.items.first(where: { $0.id == id })?.stage { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let downloads = await engine.callCount
        XCTAssertEqual(downloads, 1, "Installed, then downloaded")
    }

    func testSeveralWaitingLinksFailTogetherAfterOneFailedPreparation() async throws {
        let manager = FakeComponentManager()
        manager.ensureReadyError = MoongateError.downloadFailed("no network")
        let service = ComponentService(manager: manager)
        var reads = 0
        let adds = AddQueue(
            submit: { _, _ in reads += 1; return NewDownloadResult(startedCount: 1) },
            isBusy: { false }, cancelCurrent: {}, components: service
        )
        let links = (1...3).map { "https://www.youtube.com/watch?v=multi\($0)" }
        adds.add(links, configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()

        XCTAssertEqual(manager.ensureReadyCount, 1, "One preparation, not one per link")
        XCTAssertEqual(adds.entries.count, 3)
        for entry in adds.entries {
            XCTAssertEqual(entry.failure?.componentProblem, .preparation, entry.link)
            XCTAssertTrue(entry.failure?.detail?.contains("no network") == true)
        }
        XCTAssertEqual(reads, 0)
    }

    // MARK: Review fixes: cancellation

    func testCancellingWhilePreparingSettlesAtOnceAndThePreparationGoesOn() async throws {
        let manager = FakeComponentManager()
        manager.holdsEnsureReady = true
        let engine = ScriptedDownloadEngine(results: [.success])
        let queue = QueueManager(engine: engine)
        let service = ComponentService(manager: manager)
        queue.components = service

        let id = queue.enqueue(info: videoInfo(), request: request(), chineseMode: .off, settings: AppSettings())
        try await waitUntil { manager.heldEnsureReadyCount == 1 }
        let other = Task { try await service.prepareForDownload() }
        for _ in 0..<5 { await Task.yield() }

        queue.cancel(id)
        try await waitUntil(timeout: 1) {
            if case .cancelled? = queue.items.first(where: { $0.id == id })?.stage { return true }
            return false
        }
        XCTAssertNil(queue.items.first { $0.id == id }?.componentActivity)
        XCTAssertNil(queue.items.first { $0.id == id }?.task, "The run ended, so its slot is free")

        manager.releaseEnsureReady()
        try await other.value
        XCTAssertTrue(service.isPrepared, "The shared preparation finished for the other waiter")
        let downloads = await engine.callCount
        XCTAssertEqual(downloads, 0)
    }

    func testACancelledRepairWaiterReturnsAtOnceWhileOthersGetTheResult() async throws {
        let manager = FakeComponentManager()
        manager.holdsUpdateNow = true
        manager.updateNowOutcome = [.ytDlp: .updated(from: "a", to: "b")]
        let service = ComponentService(manager: manager)

        let cancelled = Task { await service.repairOutcome(.update(.outdatedDownloader)) }
        let waiting = Task { await service.repairOutcome(.update(.outdatedDownloader)) }
        try await waitUntil { manager.heldUpdateNowCount == 1 }
        cancelled.cancel()
        let first = await cancelled.value
        XCTAssertEqual(first, .cancelled)

        manager.releaseUpdateNow()
        let second = await waiting.value
        XCTAssertEqual(second, .changed)
        XCTAssertEqual(manager.updateNowKinds.count, 1, "One shared update")
        XCTAssertNil(service.activity)
    }

    // MARK: Review fixes: stale outdated failure

    func testTheFixActionRetriesWhenAlreadyCurrentButNotWhenTheUpdateFailed() async throws {
        let manager = FakeComponentManager()
        manager.updateNowOutcome = [.ytDlp: .alreadyCurrent(version: "b"), .deno: .alreadyCurrent(version: "2")]
        let service = ComponentService(manager: manager)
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
        XCTAssertEqual(reads, 1, "The automatic repair changed nothing: no retry")
        let id = try XCTUnwrap(adds.entries.first?.id)

        // The person asks: a failed update keeps the failure.
        manager.updateNowOutcome = [.ytDlp: .failed("offline")]
        let failedRetry = await adds.repairComponents([id], repair: .update(.outdatedDownloader))
        XCTAssertFalse(failedRetry)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(adds.entries.first?.failure?.kind, .componentOutdated)

        // Every component overridden by the environment: nothing the app could change.
        manager.updateNowOutcome = [.ytDlp: .overriddenByEnvironment(path: "/x"), .deno: .overriddenByEnvironment(path: "/y")]
        let overriddenRetry = await adds.repairComponents([id], repair: .update(.outdatedDownloader))
        XCTAssertFalse(overriddenRetry)
        XCTAssertEqual(reads, 1)

        // Already the latest (it may have been updated after the failed read): retried once.
        manager.updateNowOutcome = [.ytDlp: .alreadyCurrent(version: "c")]
        outdated = false
        let retried = await adds.repairComponents([id], repair: .update(.outdatedDownloader))
        await adds.waitUntilIdle()
        XCTAssertTrue(retried)
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(adds.entries.isEmpty)
    }

    func testTheAutomaticRepairRetriesWhenTheVersionChangedMeanwhile() async throws {
        let manager = FakeComponentManager()
        manager.updateNowOutcome = [.ytDlp: .alreadyCurrent(version: "2"), .deno: .alreadyCurrent(version: "2")]
        let service = ComponentService(manager: manager)
        var reads = 0
        let adds = AddQueue(
            submit: { link, _ in
                reads += 1
                if reads == 1 {
                    // The daily check updated yt-dlp while this read ran on the old copy.
                    manager.statusVersion = "2"
                    return NewDownloadResult(issues: [self.issue(link, .componentOutdated)])
                }
                return NewDownloadResult(startedCount: 1)
            },
            isBusy: { false }, cancelCurrent: {}, components: service
        )
        adds.add([link], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()

        XCTAssertEqual(manager.updateNowKinds, [.outdatedDownloader])
        XCTAssertEqual(reads, 2, "alreadyCurrent, but newer than what the failed read used")
        XCTAssertTrue(adds.entries.isEmpty)
    }

    func testAQueuedFixActionRetriesWhenAlreadyCurrentAndTheAutomaticOneSeesAVersionChange() async throws {
        let manager = FakeComponentManager()
        manager.updateNowOutcome = [.ytDlp: .alreadyCurrent(version: "2")]
        let engine = ScriptedDownloadEngine(results: [.failure(outdatedReason), .success]) { call in
            if call == 1 { manager.statusVersion = "2" }
        }
        let queue = QueueManager(engine: engine)
        queue.components = ComponentService(manager: manager)

        let id = queue.enqueue(info: videoInfo(), request: request(), chineseMode: .off, settings: AppSettings())
        for _ in 0..<200 {
            if case .done? = queue.items.first(where: { $0.id == id })?.stage { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        var downloads = await engine.callCount
        XCTAssertEqual(downloads, 2, "Downloaded again: the version changed during the failed download")

        // A stale failure and the fix action: alreadyCurrent still retries once.
        let staleEngine = ScriptedDownloadEngine(results: [.failure(outdatedReason), .failure(outdatedReason), .success])
        let staleQueue = QueueManager(engine: staleEngine)
        let staleManager = FakeComponentManager()
        staleManager.updateNowOutcome = [.ytDlp: .alreadyCurrent(version: "1")]
        staleQueue.components = ComponentService(manager: staleManager)
        let staleID = staleQueue.enqueue(info: videoInfo(), request: request(), chineseMode: .off, settings: AppSettings())
        _ = try await failureReason(of: staleID, in: staleQueue)
        downloads = await staleEngine.callCount
        XCTAssertEqual(downloads, 1)
        XCTAssertTrue(staleQueue.retryRepairingComponents(staleID, repair: .update(.outdatedDownloader)))
        for _ in 0..<100 {
            downloads = await staleEngine.callCount
            if downloads == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(downloads, 2, "The person asked: one more download although nothing changed")
        XCTAssertEqual(staleManager.updateNowKinds.count, 2)
    }

    // MARK: Review fixes: daily check repeats

    func testTheDailyCheckRepeatsAfterTheIntervalAndWaitsForIdleEachTime() async throws {
        let manager = FakeComponentManager()
        let service = ComponentService(manager: manager)
        defer { service.cancelDailyCheck() }
        var idle = true
        var allowOneFinalCheck = false

        let first = service.scheduleDailyCheck(after: .zero, pollInterval: .milliseconds(5), repeatEvery: .milliseconds(40)) {
            guard idle else { return false }
            if allowOneFinalCheck { idle = false }
            return true
        }
        let ran = await first.value
        XCTAssertTrue(ran)
        try await waitUntil { manager.updateIfDueCount >= 2 }

        idle = false
        try await Task.sleep(nanoseconds: 20_000_000)
        let whileBusy = manager.updateIfDueCount
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(manager.updateIfDueCount, whileBusy, "Never while a task runs")

        allowOneFinalCheck = true
        idle = true
        // The manager counts entry; the service counts completion after the await.
        try await waitUntil { service.dailyCheckRuns >= whileBusy + 1 }
        XCTAssertEqual(manager.updateIfDueCount, whileBusy + 1)
        XCTAssertEqual(service.dailyCheckRuns, whileBusy + 1)
    }

    // MARK: Helpers

    nonisolated private static let ffmpeg = ComponentLocator.Location(path: "/opt/homebrew/bin/ffmpeg", source: .homebrew)

    /// A component card as the read gives it: typed by its problem, or classified by the
    /// engine (`component` is the one the yt-dlp output or the missing binary named).
    private func issue(
        _ link: String,
        _ kind: LinkFailureKind,
        reason: String = "r",
        detail: String? = nil,
        problem: ComponentProblem? = nil,
        component: FailureComponent? = nil
    ) -> NewDownloadIssue {
        let failure = problem == nil
            ? MoongateCore.Failure(
                kind: kind == .componentOutdated ? .componentOutdated : .componentMissing,
                stage: .analyze,
                component: component
            )
            : nil
        return NewDownloadIssue(url: link, host: "youtube.com", reason: reason, detail: detail,
                                kind: kind, recovery: .components, keepsLink: true, componentProblem: problem,
                                failure: failure)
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

    private var _statusVersion = "1"

    var holdsEnsureReady = false
    var holdsUpdateNow = false
    var ensureReadyError: Error?
    /// The managed version `statuses()` reports, e.g. changed by a daily check meanwhile.
    var statusVersion: String {
        get { lock.withLock { _statusVersion } }
        set { lock.withLock { _statusVersion = newValue } }
    }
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
        let version = statusVersion
        return ManagedComponentID.allCases.map {
            ManagedComponentStatus(component: $0, availability: .managed(version: version, path: "/c/bin/\($0.rawValue)"),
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
        /// An outdated-downloader failure with this shown reason, classified as the
        /// engine's yt-dlp boundary does.
        case failure(String)
    }

    private let results: [Step]
    private let onCall: @Sendable (Int) -> Void
    private(set) var callCount = 0

    init(results: [Step], onCall: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.results = results
        self.onCall = onCall
    }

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
        onCall(callCount)
        switch step {
        case .success:
            return DownloadResult(files: [
                FileManager.default.temporaryDirectory.appendingPathComponent("component-wiring.mp4")
            ])
        case .failure(let reason):
            throw ClassifiedError(
                failure: MoongateCore.Failure(kind: .componentOutdated, stage: .download),
                legacy: .downloadFailed(reason)
            )
        }
    }

    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }

    nonisolated func invalidateInfoCache(for url: String) {}
}
