import Foundation
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

/// Which controls a task offers the phone, which of them pay, and the gate
/// that checks them again right before the app runs one.
final class TaskMapperTests: XCTestCase {
    private let paid = PaidStepPlanner.Plan(steps: [.translation], service: "DeepSeek")

    private func facts(
        _ stage: TaskFacts.Stage,
        awaitingPaid: Bool = false,
        awaitingSource: Bool = false,
        needsLogin: Bool = false,
        components: Bool = false,
        retryPlan: PaidStepPlanner.Plan = .free,
        generatedPlan: PaidStepPlanner.Plan = .free,
        platformPlan: PaidStepPlanner.Plan = .free,
        paused: Bool = false,
        progress: Double? = nil
    ) -> TaskFacts {
        TaskFacts(
            id: UUID(), libraryItemID: UUID(), title: "Video", link: "https://www.youtube.com/watch?v=x",
            stage: stage, isPaused: paused, progress: progress,
            awaitingPaidConfirmation: awaitingPaid, awaitingSubtitleSourceChoice: awaitingSource,
            needsLogin: needsLogin, hasComponentRepair: components,
            retryPlan: retryPlan, generatedSubtitlesPlan: generatedPlan, platformSubtitlesPlan: platformPlan
        )
    }

    // MARK: Mapping

    func testAPaidStopOffersOnlyItsConfirmation() {
        let task = TaskMapper.task(facts(.failed("stopped"), awaitingPaid: true, retryPlan: paid))
        XCTAssertEqual(task.attention, .paidConfirmation)
        XCTAssertEqual(task.actions, [.confirmPaid, .remove])
        XCTAssertFalse(task.actions.contains(.resume))
        XCTAssertFalse(task.actions.contains(.retry))
        XCTAssertEqual(task.paidActions, [])
        XCTAssertEqual(task.state, .waiting)
        XCTAssertEqual(task.stage, .needsAttention)
        XCTAssertEqual(task.site, "YouTube")
        XCTAssertTrue(task.id.hasPrefix("q-"))
    }

    func testThePaidStopWinsOverEveryOtherAttention() {
        let task = TaskMapper.task(facts(.failed(""), awaitingPaid: true, awaitingSource: true, needsLogin: true, components: true))
        XCTAssertEqual(task.attention, .paidConfirmation)
    }

    func testChoosingTheSubtitleListsTheChoiceThatPays() {
        let task = TaskMapper.task(facts(.failed(""), awaitingSource: true, generatedPlan: paid))
        XCTAssertEqual(task.attention, .subtitleSource)
        XCTAssertEqual(task.actions, [.usePlatformSubtitles, .useGeneratedSubtitles, .remove])
        XCTAssertEqual(task.paidActions, [.useGeneratedSubtitles])
    }

    func testAFailedTaskThatWouldPayOnRetrySaysSo() {
        XCTAssertEqual(TaskMapper.task(facts(.failed("network"), retryPlan: paid)).paidActions, [.retry])
        let free = TaskMapper.task(facts(.failed("network")))
        XCTAssertEqual(free.actions, [.retry, .remove])
        XCTAssertEqual(free.paidActions, [])
        XCTAssertEqual(free.state, .failed)
        XCTAssertEqual(free.message, "network")
        XCTAssertEqual(TaskMapper.task(facts(.cancelled, retryPlan: paid)).paidActions, [.retry])
    }

    func testSigningInHappensOnTheMac() {
        let task = TaskMapper.task(facts(.failed(""), needsLogin: true, retryPlan: paid))
        XCTAssertEqual(task.attention, .login)
        XCTAssertEqual(task.actions, [.remove])
        XCTAssertEqual(task.paidActions, [])
    }

    func testAComponentFailureRetriesWithTheRepair() {
        let task = TaskMapper.task(facts(.failed(""), components: true, retryPlan: paid))
        XCTAssertEqual(task.attention, .components)
        XCTAssertEqual(task.actions, [.retry, .remove])
        XCTAssertEqual(task.paidActions, [.retry])
    }

    func testRunningAndPausedTasks() {
        let running = TaskMapper.task(facts(.downloading, progress: 1.7))
        XCTAssertEqual(running.state, .running)
        XCTAssertEqual(running.stage, .downloading)
        XCTAssertEqual(running.actions, [.pause, .cancel])
        XCTAssertEqual(running.progress, 1)

        let paused = TaskMapper.task(facts(.translating, paused: true, progress: 0.4))
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(paused.stage, .paused)
        XCTAssertEqual(paused.actions, [.resume, .cancel])
        XCTAssertNil(paused.attention)

        XCTAssertEqual(TaskMapper.task(facts(.done)).actions, [])
        XCTAssertEqual(TaskMapper.task(facts(.done)).state, .done)
        XCTAssertEqual(TaskMapper.task(facts(.cancelling)).state, .cancelled)
    }

    func testTheStageFollowsWhatTheRunIsDoing() {
        XCTAssertEqual(TaskMapper.stage(of: .speechRecognition), .recognizing)
        XCTAssertEqual(TaskMapper.stage(of: .screenText), .screenText)
        XCTAssertEqual(TaskMapper.stage(of: .glosses), .translating)
        XCTAssertEqual(TaskMapper.stage(of: .modelDownload), .preparing)
        XCTAssertEqual(TaskMapper.stage(of: .burn), .burning)
    }

    func testLinksBeingAddedAreTasksToo() {
        let id = UUID()
        let waiting = TaskMapper.task(HostPendingAdd(id: id, link: "https://b23.tv/abc", state: .waiting, addedAt: Date()))
        XCTAssertEqual(waiting.id, "a-" + id.uuidString)
        XCTAssertEqual(waiting.state, .queued)
        XCTAssertEqual(waiting.stage, .queued)
        XCTAssertEqual(waiting.actions, [.remove])
        XCTAssertEqual(waiting.site, "Bilibili")
        XCTAssertEqual(waiting.title, "https://b23.tv/abc")

        let reading = TaskMapper.task(HostPendingAdd(id: id, link: "https://b23.tv/abc", state: .reading, addedAt: Date()))
        XCTAssertEqual(reading.state, .running)
        XCTAssertEqual(reading.stage, .preparing)

        let failed = HostPendingAdd(id: id, link: "https://b23.tv/abc", title: "标题", state: .failed("链接打不开"), addedAt: Date())
        XCTAssertEqual(TaskMapper.task(failed).actions, [.retry, .remove])
        XCTAssertEqual(TaskMapper.task(failed).message, "链接打不开")
        XCTAssertEqual(TaskMapper.task(failed).title, "标题")
        XCTAssertEqual(TaskMapper.task(failed, retryPlan: paid).paidActions, [.retry])
        XCTAssertEqual(TaskMapper.task(failed).paidActions, [])
    }

    func testTaskReferencesRoundTrip() {
        let id = UUID()
        XCTAssertEqual(HostTaskRef(id: HostTaskRef.queue(id).id), .queue(id))
        XCTAssertEqual(HostTaskRef(id: HostTaskRef.pendingAdd(id).id), .pendingAdd(id))
        XCTAssertNil(HostTaskRef(id: "x-" + id.uuidString))
        XCTAssertNil(HostTaskRef(id: "q-not-a-uuid"))
        XCTAssertNil(HostTaskRef(id: ""))
    }

    // MARK: Gate

    private func decide(_ action: RemoteTask.Action, on task: RemoteTask, confirmed: Bool = false) -> Result<HostQueueAction, RemoteFailure> {
        ControlGate.decide(ControlRequest(taskID: task.id, action: action, paidStepsConfirmed: confirmed), task: task)
    }

    private func code(_ result: Result<HostQueueAction, RemoteFailure>) -> RemoteFailure.Code? {
        if case .failure(let failure) = result { return failure.code }
        return nil
    }

    func testResumeAndRetryAreRefusedWhileAPaidStepWaits() {
        var task = TaskMapper.task(facts(.failed(""), awaitingPaid: true))
        XCTAssertEqual(code(decide(.resume, on: task)), .needsPaidConfirmation)
        XCTAssertEqual(code(decide(.retry, on: task, confirmed: true)), .needsPaidConfirmation)
        // Even a task that somehow offered them is held back.
        task.actions.formUnion([.resume, .retry])
        XCTAssertEqual(code(decide(.resume, on: task, confirmed: true)), .needsPaidConfirmation)
        XCTAssertEqual(code(decide(.retry, on: task, confirmed: true)), .needsPaidConfirmation)
    }

    func testOnlyTheConfirmationContinuesAPaidStop() {
        let waiting = TaskMapper.task(facts(.failed(""), awaitingPaid: true))
        XCTAssertEqual(try decide(.confirmPaid, on: waiting).get(), .confirmPaid)

        let failed = TaskMapper.task(facts(.failed("")))
        XCTAssertEqual(code(decide(.confirmPaid, on: failed)), .refused)
        let running = TaskMapper.task(facts(.downloading))
        XCTAssertEqual(code(decide(.confirmPaid, on: running, confirmed: true)), .refused)
    }

    func testARetryThatPaysNeedsTheExplicitYes() {
        let task = TaskMapper.task(facts(.failed(""), retryPlan: paid))
        XCTAssertEqual(code(decide(.retry, on: task)), .needsPaidConfirmation)
        XCTAssertEqual(try decide(.retry, on: task, confirmed: true).get(), .retry)

        let free = TaskMapper.task(facts(.failed("")))
        XCTAssertEqual(try decide(.retry, on: free).get(), .retry)
    }

    func testTranslatingWithAIThatPaysNeedsTheExplicitYes() {
        let task = TaskMapper.task(facts(.failed(""), awaitingSource: true, generatedPlan: paid))
        XCTAssertEqual(code(decide(.useGeneratedSubtitles, on: task)), .needsPaidConfirmation)
        XCTAssertEqual(try decide(.useGeneratedSubtitles, on: task, confirmed: true).get(), .useGeneratedSubtitles)
        XCTAssertEqual(try decide(.usePlatformSubtitles, on: task).get(), .usePlatformSubtitles)
    }

    func testControlsTheTaskDoesNotOfferAreRefused() {
        let running = TaskMapper.task(facts(.downloading))
        XCTAssertEqual(code(decide(.retry, on: running, confirmed: true)), .refused)
        XCTAssertEqual(code(decide(.remove, on: running)), .refused)
        XCTAssertEqual(try decide(.pause, on: running).get(), .pause)

        let login = TaskMapper.task(facts(.failed(""), needsLogin: true))
        XCTAssertEqual(code(decide(.retry, on: login, confirmed: true)), .refused)
    }

    func testAComponentRetryRunsTheRepair() {
        let task = TaskMapper.task(facts(.failed(""), components: true))
        XCTAssertEqual(try decide(.retry, on: task).get(), .retryRepairingComponents)
    }
}
