import Foundation
import MoongateRemoteCore
import XCTest

final class PhoneProcessingTests: XCTestCase {
    func testOnlyMovingStagesWithMatchingCurrentTaskProofCount() {
        let items = RemoteStage.allCases.map { item($0.rawValue, .processing, $0) }
        let feed = RemoteStage.allCases.map { task($0.rawValue, .running, $0) }
        let projection = project(items, liveTasks: feed)
        XCTAssertEqual(Set(projection.active.map(\.id)), [
            "preparing", "downloading", "recognizing", "translating", "screenText", "burning", "converting"
        ])
        XCTAssertTrue(project(items, liveTasks: []).active.isEmpty)
        XCTAssertTrue(project(items, liveTasks: []).unconfirmed.isEmpty, "A complete empty feed is known")
    }

    func testMixedLibraryKeepsPlaybackAndDoesNotPromoteWaitingFailedOrQueued() {
        let partial = item("partial", .processing, .translating, files: [playableFile])
        let queued = item("queued", .processing, .queued)
        let failed = item("failed", .failed, .failed)
        let attention = item("attention", .needsAttention, .needsAttention)
        let ready = item("ready", .ready, files: [playableFile])
        let library = [partial, queued, failed, attention, ready]
        let feed = [task(partial.id, .running, .translating), task(queued.id, .queued, .queued),
                    task(failed.id, .failed, .failed, actions: [.retry]),
                    task(attention.id, .waiting, .needsAttention, attention: .paidConfirmation, actions: [.confirmPaid]),
                    task(nil, .running, .recognizing)]
        let result = project(library, liveTasks: feed)
        XCTAssertEqual(result.active.map(\.id), [partial.id])
        XCTAssertTrue(result.unconfirmed.isEmpty)
        XCTAssertEqual(PlaybackChoice.choose(files: result.active.first?.files ?? [], decoders: [.h264]),
                       .play(playableFile, softSubtitles: true))
        XCTAssertEqual(feed[2].actions, [.retry])
        XCTAssertEqual(feed[3].actions, [.confirmPaid])
    }

    func testHistoricalSiblingCannotOverrideStoppedPhaseButItsRemovalRequestsOneReconciliation() {
        let id = "same-video"
        let running = task(id, .running, .recognizing, jobID: "old-slot-retried")
        let old = task(id, .done, .done, jobID: "later-historical")
        let stale = item(id, .processing, .done)
        for order in [[running, old], [old, running]] {
            let ambiguous = project([stale], liveTasks: order)
            XCTAssertTrue(ambiguous.active.isEmpty)
            XCTAssertEqual(ambiguous.unconfirmed, [id])
            XCTAssertTrue(ambiguous.checkItemIDs.isEmpty, "Same archive still reports the same phase")
        }
        let removed = PhoneProcessing.project([stale], liveTasks: [running], confirmedItems: [])
        XCTAssertTrue(removed.active.isEmpty)
        XCTAssertEqual(removed.unconfirmed, [id])
        XCTAssertEqual(removed.checkItemIDs, [id], "The host can now return a new decoration without a new revision")
        let reread = project([item(id, .processing, .recognizing)], liveTasks: [running])
        XCTAssertEqual(reread.active.map(\.id), [id])
        XCTAssertTrue(reread.unconfirmed.isEmpty)
    }

    func testCurrentLowerProgressTaskMatchesStageAndCancellationCannotSubstituteOldTask() {
        let id = "same-item"
        let older = task(id, .running, .translating, jobID: "A", progress: 0.92)
        let current = task(id, .running, .recognizing, jobID: "C", progress: 0.14)
        let state = item(id, .processing, .recognizing)
        for order in [[older, current], [current, older]] {
            XCTAssertEqual(project([state], liveTasks: order).active.first?.progress, 0.14)
        }
        let canceled = task(id, .cancelled, .cancelled, jobID: "C")
        let cancelledCard = item(id, .processing, .cancelled)
        let result = project([cancelledCard], liveTasks: [older, canceled])
        XCTAssertTrue(result.active.isEmpty)
        XCTAssertEqual(result.unconfirmed, [id])
        XCTAssertTrue(result.checkItemIDs.isEmpty)
        XCTAssertTrue(project([item(id, .failed, .failed)], liveTasks: [older, current]).active.isEmpty)
    }

    func testFreshPausedLibraryCannotLeaveOldMovingFeedVisible() {
        let id = "paused-or-resumed"
        let running = task(id, .running, .translating)
        let paused = task(id, .paused, .paused, actions: [.resume, .cancel])
        let pausedCard = item(id, .processing, .paused)
        XCTAssertTrue(project([pausedCard], liveTasks: [running]).active.isEmpty)
        XCTAssertTrue(project([pausedCard], liveTasks: [running]).checkItemIDs.isEmpty)
        XCTAssertTrue(project([pausedCard], liveTasks: [paused]).unconfirmed.isEmpty)
        let resumedCard = item(id, .processing, .translating)
        XCTAssertEqual(project([resumedCard], liveTasks: [running]).active.map(\.id), [id])
        XCTAssertTrue(project([resumedCard], liveTasks: [paused]).active.isEmpty)
    }

    func testUnidentifiableAndConflictingTasksDoNotCount() {
        let item = item("ambiguity", .processing, .translating)
        let moving = task(item.id, .running, .translating)
        let duplicate = task(item.id, .done, .done)
        let competing = task(item.id, .running, .translating, jobID: "distinct", progress: 0.97)
        XCTAssertEqual(project([item], liveTasks: [moving, moving]).active.map(\.id), [item.id])
        for feed in [[moving, duplicate], [duplicate, moving], [moving, competing], [competing, moving]] {
            let result = project([item], liveTasks: feed)
            XCTAssertTrue(result.active.isEmpty)
            XCTAssertEqual(result.unconfirmed, [item.id])
        }
    }

    func testFreshnessIsFiniteAndOnlyTaskShapesTriggerReconciliation() {
        let mark = ContinuousClock.now
        XCTAssertFalse(PhoneProcessing.isRecent(nil, at: mark))
        XCTAssertFalse(PhoneProcessing.isRecent(mark + .seconds(1), at: mark))
        XCTAssertTrue(PhoneProcessing.isRecent(mark, at: mark + .seconds(44)))
        XCTAssertFalse(PhoneProcessing.isRecent(mark, at: mark + .seconds(45)))
        let a = task("stable", .running, .downloading, progress: 0.1)
        let later = task("stable", .running, .downloading, progress: 0.7)
        let b = task("other", .done, .done)
        XCTAssertEqual(PhoneProcessing.shape(of: [a, b]), PhoneProcessing.shape(of: [b, later]))
        XCTAssertNotEqual(PhoneProcessing.shape(of: [a, b]), PhoneProcessing.shape(of: [a]))
        XCTAssertNotEqual(PhoneProcessing.shape(of: [a]), PhoneProcessing.shape(of: [task("stable", .paused, .paused)]))
    }

    func testTaskCohortRejectsAbaAndPreservesUnrelatedPlaybackCardProof() {
        let a = task("changing", .running, .translating, jobID: "A")
        let c = task("changing", .running, .recognizing, jobID: "C")
        let stable = task("unrelated", .running, .downloading, jobID: "unchanged")
        let newerProgress = task("unrelated", .running, .downloading, jobID: "unchanged", progress: 0.9)
        var cohorts = PhoneProcessing.Cohorts()
        cohorts.record([a, stable])
        let requestA = cohorts.snapshot
        cohorts.record([c, stable, a])
        let requestAC = cohorts.snapshot
        XCTAssertEqual(cohorts.confirmedItems(by: requestA), ["unrelated"])
        let items = [item("changing", .processing, .translating), item("unrelated", .processing, .downloading)]
        let newTaskButOldSnapshot = PhoneProcessing.project(items, liveTasks: [a, c, stable],
                                                            confirmedItems: cohorts.confirmedItems(by: requestA))
        XCTAssertEqual(newTaskButOldSnapshot.active.map(\.id), ["unrelated"])
        XCTAssertEqual(newTaskButOldSnapshot.checkItemIDs, ["changing"])
        let oldFailed = item("changing", .failed, .failed)
        let retryBeforeLibrary = PhoneProcessing.project([oldFailed], liveTasks: [a], confirmedItems: [])
        XCTAssertTrue(retryBeforeLibrary.active.isEmpty)
        XCTAssertEqual(retryBeforeLibrary.checkItemIDs, ["changing"], "A newer retry must not look finished before its fresh read")
        let currentTerminal = PhoneProcessing.project([oldFailed], liveTasks: [a], confirmedItems: ["changing"])
        XCTAssertTrue(currentTerminal.active.isEmpty && currentTerminal.checkItemIDs.isEmpty)
        cohorts.record([newerProgress, a, c])
        XCTAssertEqual(cohorts.snapshot, requestAC, "Progress or changed task array order is not a new cohort")
        cohorts.record([a, stable])
        XCTAssertEqual(cohorts.confirmedItems(by: requestA), ["unrelated"], "A to A via a different shape is not fresh proof")
        XCTAssertEqual(cohorts.confirmedItems(by: requestAC), ["unrelated"], "Delayed AC cannot revive after A return")
        let newlyReadA = cohorts.snapshot
        XCTAssertNotEqual(newlyReadA["changing"], requestA["changing"])
        XCTAssertEqual(cohorts.confirmedItems(by: newlyReadA), ["changing", "unrelated"])
        cohorts.record([stable])
        cohorts.record([stable, a])
        XCTAssertNotEqual(cohorts.snapshot["changing"], newlyReadA["changing"], "Removing then readding one job renews the cohort")
    }

    func testReconciliationRetriesOnceOnlyOnNewReceiptAfterTransportFailure() {
        let current = UUID(), scope = ["card": current]
        let at = ContinuousClock.now
        var checks = PhoneProcessing.Checks()
        XCTAssertTrue(checks.enqueue(current, receipt: at))
        XCTAssertTrue(checks.hasPending)
        XCTAssertFalse(checks.enqueue(current, receipt: at))
        checks.begin(1, including: scope)
        XCTAssertFalse(checks.hasPending)
        XCTAssertFalse(checks.enqueue(current, receipt: at + .milliseconds(1)), "Still in flight")
        checks.finish(1, including: scope, retryAfter: at + .milliseconds(1))
        XCTAssertFalse(checks.hasPending)
        XCTAssertFalse(checks.enqueue(current, receipt: nil), "A library callback cannot trigger a retry")
        XCTAssertFalse(checks.enqueue(current, receipt: at + .milliseconds(1)), "The last pre-failure task receipt is spent")
        XCTAssertTrue(checks.enqueue(current, receipt: at + .milliseconds(2)))
        checks.begin(2, including: scope)
        checks.finish(2, including: scope, retryAfter: at + .milliseconds(3))
        XCTAssertFalse(checks.enqueue(current, receipt: at + .seconds(5)), "The retry budget is exhausted")
        XCTAssertFalse(checks.hasPending)
    }

    func testCompleteAndNonretryableOutcomesNeverSpinOnProgress() {
        let complete = UUID(), refused = UUID()
        let scope = ["complete": complete, "refused": refused]
        let at = ContinuousClock.now
        var checks = PhoneProcessing.Checks()
        XCTAssertTrue(checks.enqueue(complete, receipt: nil))
        XCTAssertTrue(checks.enqueue(refused, receipt: nil))
        checks.begin(1, including: scope)
        checks.finish(1, including: scope, retryAfter: nil)
        XCTAssertFalse(checks.enqueue(complete, receipt: at))
        XCTAssertFalse(checks.enqueue(refused, receipt: at))
        XCTAssertFalse(checks.hasPending)
    }

    func testCohortRemovalAndOldReadCannotSpendNewCheck() {
        let old = UUID(), fresh = UUID()
        let at = ContinuousClock.now
        var checks = PhoneProcessing.Checks()
        XCTAssertTrue(checks.enqueue(old, receipt: at))
        checks.begin(1, including: ["card": old])
        checks.retain([fresh])
        XCTAssertTrue(checks.enqueue(fresh, receipt: at))
        checks.begin(2, including: ["card": fresh])
        checks.finish(1, including: ["card": old], retryAfter: at)
        checks.finish(1, including: ["card": fresh], retryAfter: at)
        XCTAssertFalse(checks.enqueue(fresh, receipt: at + .seconds(1)), "Only read 2 owns this check")
        checks.finish(2, including: ["card": fresh], retryAfter: at + .seconds(1))
        XCTAssertTrue(checks.enqueue(fresh, receipt: at + .seconds(2)))
    }

    func testAnnouncedInventoryRequiresNewExactReadEvenWhenReturningToCachedRevision() {
        var inventory = PhoneProcessing.Inventory()
        XCTAssertFalse(inventory.announce("A", verifiedRevision: "A"))
        XCTAssertTrue(inventory.announce("B", verifiedRevision: "A"))
        let heldB = inventory.begin(1)
        XCTAssertFalse(inventory.announce("B", verifiedRevision: "A"))
        XCTAssertTrue(inventory.announce("A", verifiedRevision: "A"))
        let currentA = inventory.begin(2)
        XCTAssertNotEqual(heldB, currentA)
        XCTAssertFalse(inventory.accept("A", through: heldB), "A List from before the latest A notice cannot certify it")
        XCTAssertFalse(inventory.accept("B", through: currentA), "Exact latest read returned the wrong revision")
        XCTAssertNotNil(inventory.target)
        XCTAssertTrue(inventory.accept("A", through: currentA))
        XCTAssertNil(inventory.target)
        XCTAssertFalse(inventory.accept("B", through: currentA), "A delayed mismatched callback cannot replace the settled inventory")
    }

    func testInventoryUsesOneRetryAfterAFreshTaskReceiptAndNeverAfterBadReply() {
        var inventory = PhoneProcessing.Inventory()
        let at = ContinuousClock.now
        XCTAssertTrue(inventory.announce("new", verifiedRevision: "old"))
        let request = inventory.begin(1)
        inventory.finish(1, for: request, retryAfter: at)
        XCTAssertFalse(inventory.announce("new", verifiedRevision: "old"))
        inventory.retryFromTaskReceipt(at)
        XCTAssertFalse(inventory.hasPendingRead)
        inventory.retryFromTaskReceipt(at + .milliseconds(1))
        XCTAssertTrue(inventory.hasPendingRead)
        let later = inventory.begin(2)
        XCTAssertEqual(request, later, "Retry is the same inventory notice, not a new budget")
        inventory.finish(2, for: later, retryAfter: at + .milliseconds(2))
        inventory.retryFromTaskReceipt(at + .milliseconds(3))
        XCTAssertFalse(inventory.hasPendingRead)
        XCTAssertNotNil(inventory.target, "Unproven inventory is still unknown")
        XCTAssertTrue(inventory.announce("next", verifiedRevision: "old"))
        let next = inventory.begin(3)
        inventory.finish(3, for: next, retryAfter: nil)
        inventory.retryFromTaskReceipt(at + .milliseconds(4))
        XCTAssertFalse(inventory.hasPendingRead, "A nonretryable result blocks immediate polling")
        XCTAssertTrue(inventory.accept("next", through: next), "Explicit reads may still recover this inventory")
        XCTAssertNil(inventory.target)
    }

    func testMovingFrameCanCheckInventoryRegardlessOfMembershipButNotCreateACard() {
        let ready = item("listed", .ready)
        let active = item("listed", .processing, .recognizing)
        let alreadyListed = task("listed", .running, .recognizing)
        let new = task("new", .running, .recognizing)
        let quiet = [
            task("new", .queued, .queued), task("paused", .paused, .paused),
            task("cancelled", .cancelled, .cancelled), task("attention", .running, .recognizing, attention: .paidConfirmation),
            task(nil, .running, .recognizing), task("", .running, .recognizing),
            task("failed", .failed, .failed), task("done", .done, .done)
        ]
        XCTAssertFalse(PhoneProcessing.hasMovingTaskProof(in: []))
        for row in quiet { XCTAssertFalse(PhoneProcessing.hasMovingTaskProof(in: [row])) }
        XCTAssertFalse(PhoneProcessing.hasMovingTaskProof(in: [new, quiet[0]]), "Contradictory evidence for one task ID")
        XCTAssertTrue(PhoneProcessing.hasMovingTaskProof(in: [new, new]), "An identical replay within the frame is one fact")
        XCTAssertTrue(PhoneProcessing.hasMovingTaskProof(in: [alreadyListed]))
        XCTAssertTrue(PhoneProcessing.hasMovingTaskProof(in: [new]))
        XCTAssertTrue(project([ready], liveTasks: [new]).active.isEmpty, "Only actual Library items render")
        XCTAssertEqual(project([active], liveTasks: [alreadyListed]).active.map(\.id), ["listed"])
    }

    func testFailedLibraryCheckNeedsOneLaterTaskFrameToShowProcessing() throws {
        let at = ContinuousClock.now
        let video = item("video", .processing, .translating)
        let moving = task(video.id, .running, .translating)
        var load = LibraryLoadState()
        load.reset(cachedRevision: "A")
        var cohorts = PhoneProcessing.Cohorts()
        cohorts.record([moving])
        var inventory = PhoneProcessing.Inventory()
        XCTAssertTrue(inventory.announce("B", verifiedRevision: "A"))
        let first = try XCTUnwrap(load.begin(.revision("B")))
        let notice = inventory.begin(1)
        let failedAt = at + .seconds(1)
        XCTAssertNil(try XCTUnwrap(load.complete(first, revision: nil, retryAfter: failedAt)).nextRevision)
        inventory.finish(1, for: notice, retryAfter: failedAt)
        XCTAssertEqual(load.phase, .stale)
        XCTAssertFalse(load.isReading)
        XCTAssertTrue(PhoneProcessing.project([video], liveTasks: [moving], confirmedItems: []).active.isEmpty)
        XCTAssertNil(load.begin(.processing(receipt: nil)), "Failure alone must not issue a read")
        inventory.retryFromTaskReceipt(at)
        XCTAssertFalse(inventory.hasPendingRead)
        XCTAssertNil(load.begin(.processing(receipt: at)), "A frame seen during the failed read is spent")

        let later = failedAt + .seconds(1)
        let frame = [task(video.id, .running, .translating, progress: 0.7)]
        XCTAssertTrue(PhoneProcessing.hasMovingTaskProof(in: frame))
        cohorts.record(frame)
        inventory.retryFromTaskReceipt(later)
        XCTAssertTrue(inventory.hasPendingRead)
        let retry = try XCTUnwrap(load.begin(.processing(receipt: later, revision: inventory.target?.revision)))
        let request = cohorts.snapshot
        let retryNotice = inventory.begin(2)
        XCTAssertNil(load.begin(.processing(receipt: later + .seconds(1))))
        XCTAssertNil(load.begin(.user))
        XCTAssertNil(try XCTUnwrap(load.complete(retry, revision: "B")).nextRevision)
        XCTAssertTrue(inventory.accept("B", through: retryNotice))
        inventory.finish(2, for: retryNotice, retryAfter: nil)
        XCTAssertFalse(inventory.hasPendingRead)
        XCTAssertEqual(load.phase, .loaded)
        XCTAssertFalse(load.isReading)
        let result = PhoneProcessing.project([video], liveTasks: frame, confirmedItems: cohorts.confirmedItems(by: request))
        XCTAssertEqual(result.active.map(\.id), [video.id])
        XCTAssertEqual(result.active.first?.progress, 0.7)
        XCTAssertTrue(result.checkItemIDs.isEmpty)
    }

    func testNoProcessingReadWithoutNewFrameOrAfterExhaustedRetry() throws {
        let at = ContinuousClock.now
        for cached in [nil, "cached"] {
            var load = LibraryLoadState()
            load.reset(cachedRevision: cached)
            let first = try XCTUnwrap(load.begin(.connected))
            XCTAssertNil(try XCTUnwrap(load.complete(first, revision: nil, retryAfter: at)).nextRevision)
            for _ in 0..<3 {
                XCTAssertNil(load.begin(.processing(receipt: nil)))
                XCTAssertNil(load.begin(.processing(receipt: at)))
            }
            XCTAssertEqual(load.phase, cached == nil ? .failed : .stale)
            let retry = try XCTUnwrap(load.begin(.processing(receipt: at + .seconds(1))))
            XCTAssertNil(try XCTUnwrap(load.complete(retry, revision: nil, retryAfter: at + .seconds(2))).nextRevision)
            XCTAssertNil(load.begin(.processing(receipt: at + .seconds(3))))
            let manual = try XCTUnwrap(load.begin(.user))
            XCTAssertNotNil(load.complete(manual, revision: nil))
            XCTAssertNil(load.begin(.processing(receipt: at + .seconds(4))), "Non-transport failures are final")
        }
    }

    func testProcessingRetryOnlyFollowsADifferentRevision() throws {
        for latest in ["B", "C"] {
            var load = LibraryLoadState()
            load.reset(cachedRevision: "A")
            let first = try XCTUnwrap(load.begin(.revision("B")))
            let failedAt = ContinuousClock.now
            XCTAssertNil(try XCTUnwrap(load.complete(first, revision: nil, retryAfter: failedAt)).nextRevision)
            let retry = try XCTUnwrap(load.begin(.processing(receipt: failedAt + .seconds(1), revision: "B")))
            XCTAssertNil(load.begin(.revision(latest)))
            let end = try XCTUnwrap(load.complete(retry, revision: nil, retryAfter: failedAt + .seconds(2)))
            XCTAssertEqual(end.nextRevision, latest == "C" ? "C" : nil)
            XCTAssertNil(load.begin(.processing(receipt: failedAt + .seconds(3))))
        }
    }

    func testLateAnnouncementNeedsProofEvenWhenItsRevisionIsNowCached() throws {
        var load = LibraryLoadState()
        load.reset(cachedRevision: "A")
        var inventory = PhoneProcessing.Inventory()
        XCTAssertTrue(inventory.announce("B", verifiedRevision: "A"))
        let first = try XCTUnwrap(load.begin(.revision("B")))
        let notice = inventory.begin(1)
        XCTAssertNil(try XCTUnwrap(load.complete(first, revision: "C")).nextRevision)
        XCTAssertFalse(inventory.accept("C", through: notice))
        inventory.finish(1, for: notice, retryAfter: nil)
        XCTAssertTrue(inventory.announce("C", verifiedRevision: "C"))
        XCTAssertNil(load.begin(.revision("C")))
        XCTAssertTrue(inventory.hasPendingRead)
        let check = try XCTUnwrap(load.begin(.processing(receipt: nil, revision: inventory.target?.revision)))
        let current = inventory.begin(2)
        XCTAssertNil(try XCTUnwrap(load.complete(check, revision: "C")).nextRevision)
        XCTAssertTrue(inventory.accept("C", through: current))
        XCTAssertFalse(inventory.hasPendingRead)
    }

    func testBothScreensUseOneCollectionAndUnknownIsNotKnownEmpty() throws {
        let companion = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        func phone(_ path: String) throws -> String {
            try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/\(path)"), encoding: .utf8)
        }
        let tabs = try phone("Views/MainTabs.swift")
        let model = try phone("Model/AppModel.swift")
        let cards = try phone("Views/Cards.swift")
        let detail = try phone("Views/ItemDetailView.swift")
        let activity = try phone("Views/Activity.swift")
        XCTAssertTrue(tabs.contains("let processing = model.processingItems.sorted"))
        XCTAssertTrue(tabs.contains("add(.processing, processing)") && tabs.contains("case .processing: return processing"))
        XCTAssertTrue(tabs.contains("filter == .processing ? model.processingItems : model.items"))
        XCTAssertTrue(tabs.contains("unconfirmed ? \"处理状态未确认\""))
        XCTAssertTrue(tabs.contains("($0.state == .ready || $0.canPlayOnPhone) && model.resumePoint"))
        XCTAssertTrue(model.contains("guard isOnline, hasCurrentLibrarySnapshot, taskFeed == .current,"))
        XCTAssertTrue(model.contains("taskSnapshotClient === client, let library,"))
        XCTAssertTrue(model.contains("PhoneProcessing.isRecent(processingReceipt)"))
        XCTAssertTrue(model.contains("hasCurrentLibrarySnapshot = false"))
        XCTAssertTrue(model.contains("guard self.client === client, !Task.isCancelled, order > appliedLibraryRead"))
        XCTAssertTrue(model.contains("processingInventory.accept(snapshot.revision, through: inventory)"))
        XCTAssertTrue(model.contains("taskFeed == .current, processingInventory.target == nil"))
        XCTAssertTrue(model.contains("processingLibraryCohorts = requestCohorts.filter { liveCohorts[$0.key] == $0.value }"))
        XCTAssertTrue(model.contains("tasks = list\n                        noteProcessingReceipt(client)"))
        XCTAssertTrue(model.contains("processingChecks.enqueue(cohort, receipt: receipt)"))
        XCTAssertTrue(model.contains("processingInventory.finish(order, for: inventory, retryAfter: retryable ? .now : nil)"))
        XCTAssertTrue(model.contains("processingReadsInFlight.values.contains(where: { $0[item] == cohort })"))
        XCTAssertTrue(model.contains("let requestCohorts = PhoneProcessing.isRecent(processingReceipt)"))
        XCTAssertTrue(model.contains("processingCohorts.confirmedItems(by: processingLibraryCohorts)"))
        XCTAssertTrue(cards.contains("guard state == .ready || state == .processing else { return false }"))
        XCTAssertTrue(detail.contains("TaskTransportButtons(task: task"))
        XCTAssertTrue(activity.contains("model.openTasks"))
    }

    /// These narrow classifier cases start with the requested items proved.
    private func project(_ items: [RemoteItem], liveTasks: [RemoteTask]) -> PhoneProcessing.Projection {
        PhoneProcessing.project(items, liveTasks: liveTasks, confirmedItems: Set(items.map(\.id)))
    }

    private var playableFile: RemoteFile {
        RemoteFile(id: "sample", name: "fixture.mp4", role: .original, size: 12, container: "mp4",
                   video: VideoTrackInfo(codec: .h264, width: 320, height: 180))
    }

    private func item(_ id: String, _ state: RemoteItem.State, _ stage: RemoteStage? = nil,
                      files: [RemoteFile] = []) -> RemoteItem {
        RemoteItem(id: id, title: id, addedAt: .distantPast, updatedAt: .distantPast,
                   state: state, stage: stage, progress: 0.15, files: files)
    }

    private func task(_ id: String?, _ state: RemoteTask.State, _ stage: RemoteStage,
                      attention: RemoteTask.Attention? = nil, actions: Set<RemoteTask.Action> = [],
                      jobID: String? = nil, progress: Double = 0.42) -> RemoteTask {
        RemoteTask(id: jobID ?? "work-\(id ?? "pending-link")", itemID: id, title: id ?? "Pending link",
                   state: state, stage: stage, progress: progress, attention: attention, actions: actions)
    }
}
