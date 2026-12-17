@testable import MoongateRemoteHost
import XCTest

final class FirewallTests: XCTestCase {
    private let app = "/Applications/月之门.app"

    func testAnOffFirewallBlocksNothing() {
        XCTAssertEqual(Firewall.verdict(globalState: "Firewall is disabled. (State = 0)", blockAll: nil, app: nil), .open)
    }

    func testBlockAllIsReported() {
        XCTAssertEqual(
            Firewall.verdict(
                globalState: "Firewall is enabled. (State = 1)",
                blockAll: "Firewall has block all state set to enabled.",
                app: "Incoming connection to \(app) is permitted."
            ),
            .blocksEverything
        )
    }

    func testABlockedAppIsReportedAndAnAllowedOneIsNot() {
        let on = "Firewall is enabled. (State = 1)"
        let notAll = "Firewall has block all state set to disabled."
        XCTAssertEqual(Firewall.verdict(globalState: on, blockAll: notAll, app: "Incoming connection to \(app) is blocked.\n"), .blocksApp)
        XCTAssertEqual(Firewall.verdict(globalState: on, blockAll: notAll, app: "Incoming connection to \(app) is permitted.\n"), .open)
    }

    func testAnUnreadableAnswerIsNotAVerdict() {
        XCTAssertNil(Firewall.verdict(globalState: "", blockAll: nil, app: nil))
    }
}
