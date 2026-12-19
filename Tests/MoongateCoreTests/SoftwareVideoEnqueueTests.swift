import XCTest
@testable import Moongate

final class SoftwareVideoEnqueueTests: XCTestCase {
    func testKnownRejectionCannotBeReportedAsQueued() {
        var state = SoftwareVideoRenderer.EnqueueAdmission()
        XCTAssertEqual(state.action(current: true, rendererFailed: true, requiresFlush: false), .flushAndRetry)
        XCTAssertEqual(state.action(current: true, rendererFailed: false, requiresFlush: true), .fail)
    }

    func testAcceptedRetryRestoresNormalBudgetAndStaleOwnerDoesNotSpendIt() {
        var state = SoftwareVideoRenderer.EnqueueAdmission()
        XCTAssertEqual(state.action(current: false, rendererFailed: true, requiresFlush: true), .noLongerCurrent)
        XCTAssertEqual(state.action(current: true, rendererFailed: false, requiresFlush: true), .flushAndRetry)
        XCTAssertEqual(state.action(current: true, rendererFailed: false, requiresFlush: false), .queued)
        XCTAssertEqual(state.action(current: true, rendererFailed: true, requiresFlush: false), .flushAndRetry)
    }
}
