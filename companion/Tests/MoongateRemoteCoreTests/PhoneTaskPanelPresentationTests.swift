import XCTest
@testable import MoongateRemoteCore

final class PhoneTaskPanelPresentationTests: XCTestCase {
    func testLastLocalWorkDoesNotCloseWhilePairedMacQueueIsUnconfirmed() {
        for mac in [
            PhoneTaskPanelPresentation.MacQueue.connecting, .offline, .unavailable, .syncing, .needsReconnect
        ] {
            XCTAssertTrue(mac.showsNotice)
            for hasRows in [true, false] {
                let whileWorking = PhoneTaskPanelPresentation(mac: mac, hasLocalWork: true, hasMacRows: hasRows)
                XCTAssertEqual(whileWorking.afterLocalWork, .stayOpen)
                let after = PhoneTaskPanelPresentation(mac: mac, hasLocalWork: false, hasMacRows: hasRows)
                XCTAssertEqual(after.afterLocalWork, .waitForConfirmation)
            }
        }
    }

    func testReconnectionSettlesOnlyWhenCurrentMacConfirmsItsFirstSnapshot() {
        let stages = [PhoneTaskPanelPresentation.MacQueue.offline, .connecting, .syncing]
        let awaiting = stages.map { PhoneTaskPanelPresentation(mac: $0, hasLocalWork: false, hasMacRows: false) }
        XCTAssertEqual(awaiting.map(\.afterLocalWork), Array(repeating: .waitForConfirmation, count: 3))
        XCTAssertEqual(PhoneTaskPanelPresentation(mac: .current, hasLocalWork: false, hasMacRows: false).afterLocalWork, .dismiss)
        XCTAssertEqual(PhoneTaskPanelPresentation(mac: .current, hasLocalWork: false, hasMacRows: true).afterLocalWork, .stayOpen)
    }

    func testPhoneOnlyOrCurrentEmptyKeepsIntentionalLocalCompletionBehavior() {
        for mac in [PhoneTaskPanelPresentation.MacQueue.noPair, .current] {
            XCTAssertFalse(mac.showsNotice)
            XCTAssertEqual(PhoneTaskPanelPresentation(mac: mac, hasLocalWork: true, hasMacRows: false).afterLocalWork, .stayOpen)
            XCTAssertEqual(PhoneTaskPanelPresentation(mac: mac, hasLocalWork: false, hasMacRows: false).afterLocalWork, .dismiss)
        }
    }
}
