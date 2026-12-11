import XCTest
@testable import Moongate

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
