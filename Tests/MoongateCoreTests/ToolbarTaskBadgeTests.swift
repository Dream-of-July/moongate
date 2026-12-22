import Foundation
import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

@MainActor
final class ToolbarTaskBadgeTests: XCTestCase {
    private typealias Lane = ToolbarTaskBadge.Lane

    func testOnlyWaitingHasNoRingOrPercentage() {
        let badge = ToolbarTaskBadge([.waiting, .waiting])
        XCTAssertEqual(badge.running, 0)
        XCTAssertEqual(badge.waiting, 2)
        XCTAssertNil(badge.progress)
        XCTAssertEqual(badge.restingSymbol, "clock")
        XCTAssertEqual(words(badge), "Waiting: 2")
    }

    func testOnlyPausedHasNoRingOrPercentage() {
        let badge = ToolbarTaskBadge([.paused])
        XCTAssertEqual(badge.running, 0)
        XCTAssertEqual(badge.paused, 1)
        XCTAssertNil(badge.progress)
        XCTAssertEqual(badge.restingSymbol, "pause.circle")
        XCTAssertEqual(words(badge), "Paused: 1")
    }

    func testOnlyStationaryTasksAreNotReportedAsRunning() {
        let paused = Lane.library(
            isLive: true, isQueued: false, hasProgressLane: true,
            isPaused: true, isWaitingForSlot: false, shownProgress: 0.60
        )
        let badge = ToolbarTaskBadge([paused, .waiting].compactMap { $0 })
        XCTAssertEqual(badge.running, 0)
        XCTAssertNil(badge.progress)
        XCTAssertEqual(words(badge), "Paused: 1, Waiting: 1")
    }

    func testOnlyDeterminateRunningTasksContributeProgress() {
        let badge = ToolbarTaskBadge([.waiting, .working(0.2), .paused, .working(0.8)])
        XCTAssertEqual(badge.running, 2)
        XCTAssertEqual(badge.progress, 0.5)
        XCTAssertEqual(words(badge), "Running: 2, 50%, Paused: 1, Waiting: 1")
        XCTAssertEqual(ToolbarTaskBadge([.working(0)]).progress, 0)
    }

    func testUnknownNeverBorrowsLastValueOrReportsKnownSubsetAsTotal() {
        func reading(_ shown: Double?) -> Lane? {
            .library(
                isLive: true, isQueued: false, hasProgressLane: true,
                isPaused: false, isWaitingForSlot: false, shownProgress: shown
            )
        }
        let row = ItemCard.Activity(progress: 0.34, isPaused: false, detail: "", isIndeterminate: true)
        XCTAssertNil(row.shownProgress)
        let retained = [reading(0.34), .working(0.5)].compactMap { $0 }
        XCTAssertEqual(ToolbarTaskBadge(retained).progress ?? -1, 0.42, accuracy: 0.0001)
        let unknown = ToolbarTaskBadge([reading(row.shownProgress), .working(0.5)].compactMap { $0 })
        XCTAssertEqual(unknown.running, 2)
        XCTAssertNil(unknown.progress)
        XCTAssertEqual(words(unknown), "Running: 2")
        XCTAssertEqual(ToolbarTaskBadge(retained).running, unknown.running)
    }

    func testLiveQueueAndExportWaitWhileHistoricalRowsDoNotCount() {
        XCTAssertNil(Lane.library(
            isLive: false, isQueued: true, hasProgressLane: false,
            isPaused: false, isWaitingForSlot: false, shownProgress: nil
        ))
        XCTAssertNil(Lane.library(
            isLive: false, isQueued: false, hasProgressLane: true,
            isPaused: false, isWaitingForSlot: false, shownProgress: 0.9
        ))
        XCTAssertNil(Lane.library(
            isLive: true, isQueued: false, hasProgressLane: false,
            isPaused: false, isWaitingForSlot: false, shownProgress: 0.9
        ))
        XCTAssertEqual(Lane.library(
            isLive: true, isQueued: true, hasProgressLane: false,
            isPaused: false, isWaitingForSlot: false, shownProgress: nil
        ), .waiting)
        XCTAssertEqual(Lane.library(
            isLive: true, isQueued: false, hasProgressLane: true,
            isPaused: false, isWaitingForSlot: true, shownProgress: 0.6
        ), .waiting)
        XCTAssertEqual(Lane.export(isWaitingForSlot: true, shownProgress: 0.2), .waiting)
        XCTAssertEqual(Lane.export(isWaitingForSlot: false, shownProgress: 0.2), .working(0.2))
    }

    func testResumeWaitingForItsSlotDoesNotJoinAnotherRunsProgress() {
        func lane(paused: Bool, resumeWaiting: Bool, working: Bool = true) -> Lane? {
            .library(
                isLive: true, isQueued: false, hasProgressLane: working, isPaused: paused,
                isWaitingForSlot: false, isWaitingForResumeSlot: resumeWaiting, shownProgress: 0.60
            )
        }
        func badge(_ first: Lane?) -> ToolbarTaskBadge {
            ToolbarTaskBadge([first, .working(0.20)].compactMap { $0 })
        }
        XCTAssertEqual(words(badge(lane(paused: true, resumeWaiting: false))),
                       "Running: 1, 20%, Paused: 1")
        XCTAssertEqual(words(badge(lane(paused: false, resumeWaiting: true))),
                       "Running: 1, 20%, Waiting: 1")
        XCTAssertEqual(words(badge(lane(paused: false, resumeWaiting: false))),
                       "Running: 2, 40%")
        // A cancelled task can't paint a waiting badge, even with a stale receipt.
        XCTAssertEqual(words(badge(lane(paused: false, resumeWaiting: true, working: false))),
                       "Running: 1, 20%")
    }

    func testOrdinaryStageWaitKeepsHealthyWorkVisibleButActualIndeterminateDoesNot() {
        func lane(parked: Bool, shownProgress: Double?, backgroundIsWorking: Bool = false) -> Lane? {
            .library(
                isLive: true, isQueued: false, hasProgressLane: true, isPaused: false,
                isWaitingForSlot: LibraryWorkspaceModel.toolbarStageSlotWait(
                    foregroundParked: parked, backgroundConversionIsWorking: backgroundIsWorking
                ),
                shownProgress: shownProgress
            )
        }
        func badge(_ other: Lane?) -> ToolbarTaskBadge {
            ToolbarTaskBadge([other, .working(0.8)].compactMap { $0 })
        }
        // No screen-text content started, and no burn has taken the slot.
        XCTAssertEqual(words(badge(lane(parked: true, shownProgress: nil))), "Running: 1, 80%, Waiting: 1")
        XCTAssertEqual(words(badge(lane(parked: true, shownProgress: 0.6))), "Running: 1, 80%, Waiting: 1")
        // Once the engine owns a slot, nil is actual indeterminate work.
        XCTAssertEqual(words(badge(lane(parked: false, shownProgress: nil))), "Running: 2")
        // The previous two parked cases keep B's 80%. An independently
        // working child can count once it actually has its slot back.
        XCTAssertEqual(words(badge(lane(parked: true, shownProgress: 0.6, backgroundIsWorking: true))), "Running: 2, 70%")
    }

    func testJoinedChildSlotWaitDoesNotCountItsPreviousWeightedFraction() {
        func badge(waitingForJoinedSlot: Bool) -> ToolbarTaskBadge {
            let joined = Lane.library(
                isLive: true, isQueued: false, hasProgressLane: true, isPaused: false,
                isWaitingForSlot: waitingForJoinedSlot, isWaitingForResumeSlot: false, shownProgress: 0.38
            )
            return ToolbarTaskBadge([joined, .working(0.2)].compactMap { $0 })
        }
        XCTAssertEqual(words(badge(waitingForJoinedSlot: true)), "Running: 1, 20%, Waiting: 1")
        // The identical previous fraction is valid again after actual slot ownership/Resume.
        XCTAssertEqual(words(badge(waitingForJoinedSlot: false)), "Running: 2, 29%")
    }

    func testPendingRowsKeepTheirStateAndOnlyActualReadsCountAsRunning() {
        let issue = NewDownloadIssue(
            url: "https://example.invalid/test", host: "example.invalid", reason: "Sign in first",
            kind: .loginRequired, recovery: .login(site: "example.invalid", url: nil), keepsLink: true
        )
        let states: [AddQueue.Entry.State] = [
            .waiting, .preparingComponents, .resolving, .updatingComponents, .failed(issue),
        ]
        let entries = states.map {
            AddQueue.Entry(
                id: UUID(), link: issue.url, configuration: QueuedProcessingConfiguration(),
                addedAt: Date(timeIntervalSince1970: 0), state: $0
            )
        }
        let before = entries.map(\.id)
        let badge = ToolbarTaskBadge(entries.compactMap(\.toolbarTask))
        XCTAssertEqual(entries.map(\.id), before)
        XCTAssertEqual(entries.last?.failure, issue) // The popover still has the failure.
        XCTAssertEqual(badge.waiting, 1)
        XCTAssertEqual(badge.running, 3)
        XCTAssertNil(badge.progress)
        XCTAssertEqual(words(badge), "Running: 3, Waiting: 1")
    }

    func testOutOfRangeInputsClampAndNonfiniteProgressIsUnknown() {
        XCTAssertEqual(ToolbarTaskBadge([.working(-0.3), .working(1.8)]).progress, 0.5)
        XCTAssertNil(ToolbarTaskBadge([.working(.nan), .working(0.5)]).progress)
        XCTAssertNil(ToolbarTaskBadge([.working(.infinity)]).progress)
        XCTAssertNil(ToolbarTaskBadge([.working(nil)]).progress)
        XCTAssertEqual(words(ToolbarTaskBadge([])), "")
    }

    func testWaitingAndPausedWordsAreLocalized() {
        let badge = ToolbarTaskBadge([.paused, .waiting])
        XCTAssertEqual(BrowseAccessibility.activityValue(badge, localizer: Localizer(language: .zhHans)),
                       "1 个已暂停, 1 个等待中")
        XCTAssertEqual(BrowseAccessibility.activityValue(badge, localizer: Localizer(language: .zhHant)),
                       "1 個已暫停, 1 個等待中")
    }

    private func words(_ badge: ToolbarTaskBadge) -> String {
        BrowseAccessibility.activityValue(badge, localizer: Localizer(language: .en))
    }
}
