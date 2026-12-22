import XCTest
@testable import MoongateRemoteCore

@MainActor final class PhoneMacRemovalTests: XCTestCase {
    func testOnlyCompletedRefreshesAndTerminalReceiptsRetireTheirID() async {
        let removal = PhoneMacRemoval()
        let pairing = SaveToPhone.PairingGeneration(UUID())
        let failure = RemoteFailure(.hostError, "incomplete")
        var ids = Set<UUID>(), refreshes = 0
        for response in [RemoveItemReply.busy, .missing, .partialFailure(failure), .completed] {
            await removal.remove(itemID: "clip", current: { pairing }, send: { request in
                XCTAssertEqual(removal.state, .removing)
                XCTAssertEqual(request.itemID, "clip")
                XCTAssertTrue(ids.insert(request.requestID).inserted)
                return response
            }, refresh: { refreshes += 1 })
            switch response {
            case .completed: XCTAssertEqual(removal.state, .completed)
            case .refused(let failure): XCTAssertEqual(removal.state, .refused(failure.message))
            case .partialFailure:
                guard case .partialFailure(let message) = removal.state else { return XCTFail() }
                XCTAssertTrue(message.contains("incomplete"))
            }
            XCTAssertFalse(removal.canRetry)
            XCTAssertEqual(refreshes, response == .completed ? 1 : 0)
        }
    }

    func testLostReplyRetriesTheSameRequestButNotOnAReplacementPairing() async {
        let removal = PhoneMacRemoval()
        var pairing = SaveToPhone.PairingGeneration(UUID())
        var refreshes = 0
        for replace in [false, true] {
            await removal.remove(itemID: "clip", current: { pairing }, send: { _ in
                throw URLError(.networkConnectionLost)
            }, refresh: { XCTFail() })
            let original = removal.request
            XCTAssertTrue(removal.canRetry)
            if replace { pairing = .init(UUID()) }
            await removal.remove(itemID: "clip", current: { pairing }, send: { request in
                XCTAssertFalse(replace)
                XCTAssertEqual(original, request)
                return .completed
            }, refresh: { refreshes += 1 })
            XCTAssertEqual(refreshes, 1)
            XCTAssertEqual(removal.state == .completed, !replace)
        }
    }

    func testChangedPairingDuringRequestAndThrownRefusalAreNotCompletion() async {
        let removal = PhoneMacRemoval()
        var pairing = SaveToPhone.PairingGeneration(UUID())
        for switched in [false, true] {
            await removal.remove(itemID: "clip", current: { pairing }, send: { _ in
                if !switched { throw RemoteFailure(.unsupported, "unsupported") }
                pairing = .init(UUID())
                return .completed
            }, refresh: { XCTFail() })
            guard case .refused = removal.state else { return XCTFail() }
        }
    }

    func testUnknownHostResultSurvivesAnInterveningRemoval() async {
        let removal = PhoneMacRemoval()
        let pairing = SaveToPhone.PairingGeneration(UUID())
        await removal.remove(itemID: "a", current: { pairing }, send: { _ in
            throw RemoteFailure(.hostError, "unknown")
        }, refresh: { XCTFail() })
        XCTAssertTrue(removal.canRetry)
        let first = removal.request
        await removal.remove(itemID: "b", current: { pairing }, send: { _ in .completed }, refresh: {})
        await removal.remove(itemID: "a", current: { pairing }, send: { request in
            XCTAssertEqual(first, request)
            return .completed
        }, refresh: {})
    }
}
