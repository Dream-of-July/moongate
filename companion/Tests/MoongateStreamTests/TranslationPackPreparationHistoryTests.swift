import XCTest
import MoongateStream

final class TranslationPackPreparationHistoryTests: XCTestCase {
    private func starting(_ phase: inout TranslationPackInstallState,
                          history: inout TranslationPackPreparationHistory) throws -> TranslationPackInstallState.Ticket {
        let english = try XCTUnwrap(phase.select(source: "en-US"))
        phase.recordAvailability(.supported, for: english, pending: false)
        let attempt = try XCTUnwrap(phase.beginInstall(source: "en-US"))
        XCTAssertTrue(phase.claim(attempt))
        XCTAssertTrue(history.start(attempt))
        return attempt
    }

    func testStillSupportedAfterAtoBtoACannotTriggerSecondPreparation() throws {
        var phase = TranslationPackInstallState()
        var history = TranslationPackPreparationHistory()
        let old = try starting(&phase, history: &history)
        let japanese = try XCTUnwrap(phase.select(source: "ja-JP"))
        phase.recordAvailability(.supported, for: japanese, pending: history.pending(source: "ja-JP") != nil)
        XCTAssertTrue(phase.phase(for: "ja-JP").canInstall)
        let english = try XCTUnwrap(phase.select(source: "en-US"))
        phase.recordAvailability(.supported, for: english, pending: history.pending(source: "en-US") != nil)
        XCTAssertEqual(phase.phase(for: "en-US"), .waiting)
        XCTAssertNil(phase.beginInstall(source: "en-US"))
        XCTAssertEqual(history.pending(source: "en-US"), old.id)
    }

    func testReopenedSettingsDoesNotForgetActiveRequestButOsInstalledClearsIt() throws {
        var firstView = TranslationPackInstallState()
        var history = TranslationPackPreparationHistory()
        let old = try starting(&firstView, history: &history)
        firstView.reset()
        var reopened = TranslationPackInstallState()
        let english = try XCTUnwrap(reopened.select(source: "en-US"))
        reopened.recordAvailability(.supported, for: english, pending: history.pending(source: "en-US") != nil)
        XCTAssertEqual(reopened.phase(for: "en-US"), .waiting)
        XCTAssertNil(reopened.beginInstall(source: "en-US"))
        history.resolve(source: "en-US", attempt: old.id)
        reopened.recordAvailability(.installed, for: english, pending: false)
        XCTAssertNil(history.pending(source: "en-US"))
        XCTAssertEqual(reopened.phase(for: "en-US"), .installed)
    }

    func testCancellationAfterStartingKeepsWaitingButUnstartedCancellationDoesNot() throws {
        var phase = TranslationPackInstallState()
        var history = TranslationPackPreparationHistory()
        let old = try starting(&phase, history: &history)
        phase.cancel(old, pending: history.pending(source: "en-US") != nil)
        XCTAssertEqual(phase.phase(for: "en-US"), .waiting)
        XCTAssertNil(phase.beginInstall(source: "en-US"))
        let japanese = try XCTUnwrap(phase.select(source: "ja-JP"))
        phase.recordAvailability(.supported, for: japanese, pending: false)
        let queuedOnly = try XCTUnwrap(phase.beginInstall(source: "ja-JP"))
        phase.cancel(queuedOnly, pending: false)
        XCTAssertEqual(phase.phase(for: "ja-JP"), .downloadable)
        XCTAssertNil(history.pending(source: "ja-JP"))
    }

    func testExplicitRecoveryRequiresExactMarkerAndOldReceiptsCannotEraseNewOwner() throws {
        var phase = TranslationPackInstallState()
        var history = TranslationPackPreparationHistory()
        let old = try starting(&phase, history: &history)
        phase.cancel(old, pending: true)
        let recovery = try XCTUnwrap(phase.beginInstall(source: "en-US", replacing: old.id, checkedAt: .now))
        XCTAssertTrue(phase.claim(recovery))
        XCTAssertTrue(history.start(recovery))
        history.resolve(source: "en-US", attempt: old.id)
        history.abandonBeforeNativeStart(old)
        XCTAssertEqual(history.pending(source: "en-US"), recovery.id)
        history.abandonBeforeNativeStart(recovery)
        XCTAssertEqual(history.pending(source: "en-US"), old.id, "Failed recovery does not prove the earlier request stopped.")
        history.resolve(source: "en-US", attempt: recovery.id)
        XCTAssertEqual(history.pending(source: "en-US"), old.id)
    }

    func testUnknownReadinessShowsNeutralStatusWithoutPendingAndWaitsWithPending() throws {
        var phase = TranslationPackInstallState()
        let initial = try XCTUnwrap(phase.select(source: "ja-JP"))
        phase.recordAvailability(.unknown, for: initial, pending: false)
        XCTAssertEqual(phase.phase(for: "ja-JP"), .unknown)
        XCTAssertNil(phase.beginInstall(source: "ja-JP"))
        phase.recordAvailability(.supported, for: initial, pending: false)
        XCTAssertEqual(phase.phase(for: "ja-JP"), .downloadable)

        var history = TranslationPackPreparationHistory()
        let attempt = try starting(&phase, history: &history)
        let english = attempt.scope
        phase.finishInstall(attempt, with: .availability(.unknown))
        phase.recordAvailability(.unknown, for: english, pending: true)
        XCTAssertEqual(phase.phase(for: "en-US"), .waiting)
        XCTAssertEqual(history.pending(source: "en-US"), attempt.id)
        XCTAssertFalse(TranslationPackInstallState.Availability.unknown.confirmsOutcome)
    }

    func testRecoveryWithFreshInstalledUnsupportedOrUnknownNeverAsksToPrepare() throws {
        var phase = TranslationPackInstallState()
        var history = TranslationPackPreparationHistory()
        let old = try starting(&phase, history: &history)
        phase.cancel(old, pending: true)
        let recovery = try XCTUnwrap(phase.beginInstall(source: "en-US", replacing: old.id, checkedAt: .now))
        XCTAssertTrue(phase.claim(recovery))
        XCTAssertEqual(history.recoveryDecision(recovery, readiness: .installed), .settle(.installed))
        XCTAssertEqual(history.recoveryDecision(recovery, readiness: .unsupported), .settle(.unsupported))
        XCTAssertEqual(history.recoveryDecision(recovery, readiness: .unknown), .wait)
        XCTAssertEqual(history.recoveryDecision(recovery, readiness: .supported), .prepare)
        XCTAssertEqual(history.pending(source: "en-US"), old.id, "Readiness checks cannot replace the previous attempt.")
    }

    func testRecoveryProofThatExpiresDuringReadOnlyCheckCannotReplacePriorAttempt() throws {
        var phase = TranslationPackInstallState()
        var history = TranslationPackPreparationHistory()
        let old = try starting(&phase, history: &history)
        phase.cancel(old, pending: true)
        let now = ContinuousClock.now
        let recovery = try XCTUnwrap(phase.beginInstall(source: "en-US", replacing: old.id, checkedAt: now))
        XCTAssertTrue(phase.claim(recovery))
        XCTAssertTrue(history.allowsRecoveryCheck(recovery, now: now + .seconds(59)))
        XCTAssertEqual(history.recoveryDecision(recovery, readiness: .supported, now: now + .seconds(60)), .wait)
        XCTAssertEqual(history.pending(source: "en-US"), old.id)
    }

    func testDefiniteOriginalFailureClearsPendingAndCanUseNormalRetry() throws {
        var phase = TranslationPackInstallState()
        var history = TranslationPackPreparationHistory()
        let attempt = try starting(&phase, history: &history)
        history.abandonBeforeNativeStart(attempt)
        phase.finishInstall(attempt, with: .failed)
        XCTAssertNil(history.pending(source: "en-US"))
        let retry = try XCTUnwrap(phase.beginInstall(source: "en-US"))
        XCTAssertTrue(history.start(retry))
    }
}
