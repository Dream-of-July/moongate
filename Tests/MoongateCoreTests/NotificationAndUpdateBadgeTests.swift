import UserNotifications
import XCTest
@testable import Moongate
@testable import MoongateCore

@MainActor
final class CompletionNotifierTests: XCTestCase {
    private func requests(resultIsOnScreen: Bool, notificationsEnabled: Bool = true) -> [UNNotificationRequest] {
        var posted: [UNNotificationRequest] = []
        var settings = AppSettings()
        settings.completionNotificationsEnabled = notificationsEnabled
        settings.completionSoundEnabled = false
        let notifier = SystemQueueCompletionNotifier(
            settingsProvider: { settings },
            resultIsOnScreen: { resultIsOnScreen },
            post: { posted.append($0) }
        )
        notifier.queueDidComplete(QueueCompletionNotification(
            completedCount: 1, partialFailureCount: 0, failedCount: 0, cancelledCount: 0,
            titles: ["Video"], libraryItemIDs: [itemID]
        ))
        return posted
    }

    private let itemID = UUID()

    func testPostsWheneverTheResultIsNotOnScreen() throws {
        XCTAssertTrue(requests(resultIsOnScreen: true).isEmpty)
        XCTAssertTrue(requests(resultIsOnScreen: false, notificationsEnabled: false).isEmpty)

        let request = try XCTUnwrap(requests(resultIsOnScreen: false).first)
        XCTAssertEqual(request.content.body, "Video")
        XCTAssertEqual(
            CompletionNotificationPayload(userInfo: request.content.userInfo)?.libraryItemID,
            itemID
        )
    }
}

final class UpdateTaskBlockTests: XCTestCase {
    func testNoticeFollowsTheLiveCountAndDoesNotComeBack() {
        var block = UpdateTaskBlock()
        block.openTaskCountDidChange(to: 3)
        XCTAssertNil(block.visibleCount, "Running tasks alone say nothing")

        XCTAssertTrue(block.refusesCheck(openTaskCount: 3))
        XCTAssertEqual(block.visibleCount, 3)
        block.openTaskCountDidChange(to: 1)
        XCTAssertEqual(block.visibleCount, 1)
        block.openTaskCountDidChange(to: 0)
        XCTAssertNil(block.visibleCount)
        block.openTaskCountDidChange(to: 2)
        XCTAssertNil(block.visibleCount, "Later tasks do not bring an old notice back")
    }

    func testCheckIsAllowedWithoutOpenTasks() {
        var block = UpdateTaskBlock()
        XCTAssertFalse(block.refusesCheck(openTaskCount: 0))
        XCTAssertNil(block.visibleCount)
    }
}

final class CompletionNotificationPayloadTests: XCTestCase {
    func testRoundTrip() throws {
        let payload = CompletionNotificationPayload(libraryItemID: UUID())
        // The system archives userInfo, so it may only hold property-list values.
        let data = try PropertyListSerialization.data(fromPropertyList: payload.userInfo, format: .binary, options: 0)
        let restored = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
        XCTAssertEqual(CompletionNotificationPayload(userInfo: restored), payload)
    }

    func testUnknownOrDamagedUserInfoIsIgnored() {
        XCTAssertNil(CompletionNotificationPayload(userInfo: [:]))
        XCTAssertNil(CompletionNotificationPayload(userInfo: ["moongate.libraryItemID": "not-an-id"]))
        XCTAssertNil(CompletionNotificationPayload(userInfo: ["moongate.libraryItemID": 7]))
    }
}

final class UpdateBadgeStateTests: XCTestCase {
    private func state(after events: UpdateBadgeState.Event...) -> UpdateBadgeState {
        events.reduce(into: UpdateBadgeState.none) { $0.apply($1) }
    }

    func testBadgeFollowsWhatSparkleFound() {
        XCTAssertFalse(UpdateBadgeState.none.showsBadge)
        XCTAssertTrue(state(after: .foundUpdate).showsBadge)
        XCTAssertFalse(state(after: .noUpdateFound).showsBadge)
        XCTAssertFalse(state(after: .foundUpdate, .noUpdateFound).showsBadge)
        XCTAssertFalse(state(after: .foundUpdate, .skipped).showsBadge)
        XCTAssertFalse(state(after: .foundUpdate, .installChosen).showsBadge)
    }

    func testFailuresNeverLightTheBadgeNorHideARealUpdate() {
        XCTAssertFalse(state(after: .aborted).showsBadge)
        XCTAssertFalse(state(after: .noUpdateFound, .aborted).showsBadge, "Sparkle reports no update as an abort, too")
        XCTAssertTrue(state(after: .foundUpdate, .aborted).showsBadge)
        XCTAssertTrue(
            state(after: .foundUpdate, .installChosen, .aborted).showsBadge,
            "A cancelled or failed install leaves the update available"
        )
    }
}
