import XCTest
@testable import Moongate

@MainActor
final class SoftwarePlaybackStartupTests: XCTestCase {
    func testMissingFirstQueuedSoftwarePictureRequiresFallback() {
        XCTAssertTrue(PlaybackSession.softwarePictureTimeoutRequiresFallback(
            decodesInSoftware: true, viewIsAttached: true, hasQueuedPicture: false
        ))
    }

    func testExistingQueuedSoftwarePictureKeepsTheOrdinarySeekRecovery() {
        XCTAssertFalse(PlaybackSession.softwarePictureTimeoutRequiresFallback(
            decodesInSoftware: true, viewIsAttached: true, hasQueuedPicture: true
        ))
        XCTAssertFalse(PlaybackSession.softwarePictureTimeoutRequiresFallback(
            decodesInSoftware: true, viewIsAttached: false, hasQueuedPicture: false
        ))
        XCTAssertFalse(PlaybackSession.softwarePictureTimeoutRequiresFallback(
            decodesInSoftware: false, viewIsAttached: true, hasQueuedPicture: false
        ))
    }
}
