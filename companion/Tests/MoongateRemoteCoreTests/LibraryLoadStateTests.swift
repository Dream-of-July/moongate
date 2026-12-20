import XCTest
@testable import MoongateRemoteCore

final class LibraryLoadStateTests: XCTestCase {
    func testHelloAndInitialFailureStayDistinctAndOneManualRetryCanRecoverEmpty() throws {
        var load = LibraryLoadState()
        XCTAssertEqual(load.phase, .idle)
        let first = try XCTUnwrap(load.begin(.connected))
        XCTAssertEqual(load.phase, .loading)
        XCTAssertNil(load.begin(.revision("pending")))
        XCTAssertNil(try XCTUnwrap(load.complete(first, revision: nil)).nextRevision)
        XCTAssertEqual(load.phase, .failed)
        for _ in 1...5 { XCTAssertNil(load.begin(.revision("pending"))) }
        XCTAssertEqual(load.phase, .failed)

        let retry = try XCTUnwrap(load.begin(.user))
        XCTAssertEqual(load.phase, .loading)
        for _ in 1...5 { XCTAssertNil(load.begin(.user)) }
        XCTAssertNotNil(load.complete(retry, revision: "valid-empty-snapshot"))
        XCTAssertEqual(load.phase, .loaded)
        XCTAssertNil(load.complete(first, revision: "stale"))
    }

    func testASecondFailureReturnsToVisibleRetry() throws {
        var load = LibraryLoadState()
        let first = try XCTUnwrap(load.begin(.connected))
        XCTAssertNil(try XCTUnwrap(load.complete(first, revision: nil)).nextRevision)
        let retry = try XCTUnwrap(load.begin(.user))
        XCTAssertNotNil(load.complete(retry, revision: nil))
        XCTAssertEqual(load.phase, .failed)
    }

    func testCachedSnapshotNeverTurnsIntoInitialFailure() throws {
        var load = LibraryLoadState()
        load.reset(cachedRevision: "A")
        XCTAssertEqual(load.phase, .loaded)
        let request = try XCTUnwrap(load.begin(.connected))
        XCTAssertEqual(load.phase, .loaded)
        let completion = try XCTUnwrap(load.complete(request, revision: nil))
        XCTAssertNil(completion.nextRevision)
        XCTAssertEqual(load.phase, .stale)
        XCTAssertFalse(load.isReading)
        XCTAssertNotNil(load.begin(.user))
        XCTAssertEqual(load.phase, .stale)
        XCTAssertTrue(load.isReading)
    }

    func testNewPairingInvalidatesPreviousReadAndPendingEvents() throws {
        var load = LibraryLoadState()
        let old = try XCTUnwrap(load.begin(.connected))
        XCTAssertNil(load.begin(.revision("old host")))
        load.reset(cachedRevision: nil)
        XCTAssertEqual(load.phase, .idle)
        let replacement = try XCTUnwrap(load.begin(.connected))
        XCTAssertNil(load.complete(old, revision: "old snapshot"))
        XCTAssertEqual(load.phase, .loading)
        XCTAssertNil(load.begin(.user))
        XCTAssertNil(try XCTUnwrap(load.complete(replacement, revision: "new host")).nextRevision)
        XCTAssertEqual(load.phase, .loaded)
    }

    func testManyChangesCoalesceAndKnownRevisionNeedsNoFollowUp() throws {
        var load = LibraryLoadState()
        let first = try XCTUnwrap(load.begin(.connected))
        for revision in ["first", "second", "latest"] {
            XCTAssertNil(load.begin(.revision(revision)))
        }
        XCTAssertEqual(try XCTUnwrap(load.complete(first, revision: "first")).nextRevision, "latest")

        let next = try XCTUnwrap(load.begin(.revision("latest")))
        XCTAssertNil(load.begin(.revision("latest")))
        XCTAssertNil(try XCTUnwrap(load.complete(next, revision: "latest")).nextRevision)
    }

    func testCachedFailureKeepsUsefulInFlightAnnouncedRevision() throws {
        var load = LibraryLoadState()
        let seed = try XCTUnwrap(load.begin(.connected))
        XCTAssertNotNil(load.complete(seed, revision: "A"))
        let refresh = try XCTUnwrap(load.begin(.user))
        XCTAssertNil(load.begin(.revision("B")))
        let failure = try XCTUnwrap(load.complete(refresh, revision: nil))
        XCTAssertEqual(failure.nextRevision, "B", "Host need not announce B twice.")
        XCTAssertEqual(load.phase, .stale)
    }

    func testRedundantIdleAIsIgnoredButAWhileWaitingForBIsRetained() throws {
        var load = LibraryLoadState()
        load.reset(cachedRevision: "A")
        XCTAssertNil(load.begin(.revision("A")))
        let refresh = try XCTUnwrap(load.begin(.revision("B")))
        XCTAssertNil(load.begin(.revision("A")))
        XCTAssertEqual(try XCTUnwrap(load.complete(refresh, revision: "B")).nextRevision, "A")
        let returnToA = try XCTUnwrap(load.begin(.revision("A")))
        XCTAssertNil(try XCTUnwrap(load.complete(returnToA, revision: "A")).nextRevision)
        XCTAssertNil(load.begin(.revision("A")))
    }

    func testFailureRecoveryDoesNotChainAndAllowsManualRetry() throws {
        var load = LibraryLoadState()
        load.reset(cachedRevision: "A")
        let refresh = try XCTUnwrap(load.begin(.revision("B")))
        XCTAssertNil(load.begin(.revision("B")))
        XCTAssertNil(load.begin(.revision("C")))
        XCTAssertEqual(try XCTUnwrap(load.complete(refresh, revision: nil)).nextRevision, "C")
        let automatic = try XCTUnwrap(load.begin(.followingFailure("C")))
        XCTAssertNil(load.begin(.user))
        XCTAssertNil(load.begin(.revision("D")))
        XCTAssertNil(try XCTUnwrap(load.complete(automatic, revision: nil)).nextRevision)
        XCTAssertEqual(load.phase, .stale)
        let retry = try XCTUnwrap(load.begin(.user))
        XCTAssertNotNil(load.complete(retry, revision: "D"))
        XCTAssertEqual(load.phase, .loaded)
    }

    func testRepeatingRequestedRevisionOrReturningToCacheCannotTriggerFailureFollowUp() throws {
        for latest in ["A", "B"] {
            var load = LibraryLoadState()
            load.reset(cachedRevision: "A")
            let refresh = try XCTUnwrap(load.begin(.revision("B")))
            XCTAssertNil(load.begin(.revision("C")))
            XCTAssertNil(load.begin(.revision(latest)))
            XCTAssertNil(try XCTUnwrap(load.complete(refresh, revision: nil)).nextRevision)
            XCTAssertEqual(load.phase, .stale)
        }
    }

}
