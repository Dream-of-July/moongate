import XCTest
import MoongateCore
@testable import Moongate

@MainActor
final class SettingsDraftCoordinatorTests: XCTestCase {
    func testOrdinaryChangesDebounceToTheLatestPersistence() {
        let scheduler = ManualSettingsDraftScheduler()
        let coordinator = SettingsDraftCoordinator(scheduler: scheduler, delay: 0.4)
        var persisted: [String] = []

        coordinator.record(.ordinary) {
            persisted.append("first")
            return true
        }
        coordinator.record(.ordinary) {
            persisted.append("latest")
            return true
        }

        XCTAssertEqual(scheduler.scheduledCount, 2)
        scheduler.runAll()
        XCTAssertEqual(persisted, ["latest"])
        XCTAssertFalse(coordinator.requiresExplicitCommit)
    }

    func testSensitiveCommitAfterFailureRequiresDeliberateRetryInsteadOfPaneOrFocus() {
        let coordinator = SettingsDraftCoordinator(scheduler: ManualSettingsDraftScheduler())
        let live = AppSettings()
        var draft = live
        draft.translationAuthToken = "synthetic-test-value"
        var recovery = SettingsDraftRecovery()
        var attempts = 0
        var written = live
        func persist() -> Bool {
            switch recovery.save(draft, current: live, write: { value in
                attempts += 1
                if attempts == 1 { throw CocoaError(.fileWriteUnknown) }
                written = value
            }) {
            case .success: return true
            case .failure: return false
            }
        }

        coordinator.record(.sensitive) { XCTFail("Sensitive typing never autosaves"); return false }
        XCTAssertTrue(coordinator.requiresExplicitCommit)
        // First departure still attempts to save a pending sensitive edit.
        XCTAssertFalse(coordinator.commitOnNavigation(hasFailedDraft: recovery.hasFailure, persist))
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(written, live)
        let held = recovery.failed
        XCTAssertNotNil(held)

        // Both pane changes and credential focus changes reach this same gate.
        for _ in 0..<3 {
            XCTAssertFalse(coordinator.commitOnNavigation(hasFailedDraft: recovery.hasFailure, persist))
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(recovery.failed, held)
        XCTAssertTrue(coordinator.requiresExplicitCommit)

        XCTAssertTrue(coordinator.commitImmediately(persist))
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(written, draft)
        XCTAssertFalse(recovery.hasFailure)
        XCTAssertFalse(coordinator.requiresExplicitCommit)
    }

    func testSensitiveChangeCannotBePersistedByFollowingOrdinaryChange() {
        let scheduler = ManualSettingsDraftScheduler()
        let coordinator = SettingsDraftCoordinator(scheduler: scheduler, delay: 0.4)
        var persisted: [String] = []

        coordinator.record(.ordinary) {
            persisted.append("ordinary before sensitive")
            return true
        }
        coordinator.record(.sensitive) {
            persisted.append("sensitive should not autosave")
            return true
        }
        coordinator.record(.ordinary) {
            persisted.append("ordinary after sensitive")
            return true
        }

        scheduler.runAll()
        XCTAssertTrue(persisted.isEmpty)
        XCTAssertTrue(coordinator.requiresExplicitCommit)

        XCTAssertFalse(coordinator.commitImmediately {
            persisted.append("failed explicit save")
            return false
        })
        XCTAssertTrue(coordinator.requiresExplicitCommit)

        XCTAssertTrue(coordinator.commitImmediately {
            persisted.append("successful explicit save")
            return true
        })
        XCTAssertEqual(persisted, ["failed explicit save", "successful explicit save"])
        XCTAssertFalse(coordinator.requiresExplicitCommit)
    }
}

@MainActor
private final class ManualSettingsDraftScheduler: SettingsDraftScheduling {
    private final class Work: SettingsDraftScheduledWork {
        var isCancelled = false
        let operation: @MainActor () -> Void

        init(operation: @escaping @MainActor () -> Void) {
            self.operation = operation
        }

        func cancel() {
            isCancelled = true
        }
    }

    private var works: [Work] = []

    var scheduledCount: Int { works.count }

    @discardableResult
    func schedule(
        after delay: TimeInterval,
        operation: @escaping @MainActor () -> Void
    ) -> any SettingsDraftScheduledWork {
        let work = Work(operation: operation)
        works.append(work)
        return work
    }

    func runAll() {
        let pending = works
        works.removeAll()
        for work in pending where !work.isCancelled {
            work.operation()
        }
    }
}
