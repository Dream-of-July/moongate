import XCTest
@testable import MoongateRemoteCore

final class PlayerReadingStateTests: XCTestCase {
    private func browsing() -> TranscriptFollow {
        var follow = TranscriptFollow()
        follow.touchBegan()
        follow.touchSettled()
        return follow
    }

    // MARK: 回到当前句

    func testReturnScrollSurvivesPlaybackRefreshes() {
        var follow = browsing()
        follow.returnToCurrent()
        XCTAssertTrue(follow.isFollowing)
        // Same cue measured late, the next cue, and a burst of short cues.
        for cues in [0, 1, 2, 7, -3] {
            XCTAssertEqual(follow.scrollDuration(cues: cues, cueDuration: 0.1, reduceMotion: false),
                           TranscriptFollow.returnDuration)
        }
        follow.landed(follow.turn)
        XCTAssertFalse(follow.isReturning)
        XCTAssertEqual(follow.scrollDuration(cues: 1, cueDuration: 0.3, reduceMotion: false), 0.3)
        XCTAssertNil(follow.scrollDuration(cues: 0, cueDuration: 0.3, reduceMotion: false))
        XCTAssertNil(follow.scrollDuration(cues: 9, cueDuration: 0.3, reduceMotion: false))
    }

    func testRepeatedReturnIsOneReturn() {
        var follow = browsing()
        follow.returnToCurrent()
        let first = follow
        follow.returnToCurrent()
        XCTAssertEqual(follow, first)
    }

    func testTouchDuringReturnWinsAndTheOldLandingIsDropped() {
        var follow = browsing()
        follow.returnToCurrent()
        let old = follow.turn
        follow.touchBegan()
        XCTAssertFalse(follow.isFollowing)
        follow.touchSettled()
        follow.returnToCurrent()
        follow.landed(old)
        XCTAssertTrue(follow.isReturning, "An earlier return must not end the current one.")
    }

    func testReduceMotionPlacesDirectly() {
        var follow = browsing()
        follow.returnToCurrent()
        XCTAssertNil(follow.scrollDuration(cues: 1, cueDuration: 0.4, reduceMotion: true))
    }

    func testReturnIsOfferedOnlyWhenTheCueIsOutOfSight() {
        XCTAssertFalse(TranscriptFollow().offersReturn(currentVisible: false))
        XCTAssertFalse(browsing().offersReturn(currentVisible: true))
        XCTAssertTrue(browsing().offersReturn(currentVisible: false))
    }

    // MARK: Going back alone

    func testGoesBackAloneOnlyWhenPlayingUntouchedAndOutOfSight() {
        var follow = TranscriptFollow()
        func may(_ visible: Bool = false, playing: Bool = true, focus: Bool = false) -> Bool {
            follow.mayReturnAlone(currentVisible: visible, isPlaying: playing, hasReadingFocus: focus)
        }
        XCTAssertFalse(may(), "Following already.")
        follow.touchBegan()
        XCTAssertFalse(may(), "A finger or inertia still moves the list.")
        follow.touchSettled()
        XCTAssertTrue(may())
        XCTAssertFalse(may(true))
        XCTAssertFalse(may(playing: false))
        XCTAssertFalse(may(focus: true))
        follow.returnToCurrent()
        XCTAssertFalse(may(), "Once for each browsing.")
        follow.landed(follow.turn)
        XCTAssertFalse(may())
    }

    func testEveryTouchRestartsTheIdleClock() {
        var follow = browsing()
        let idle = follow.turn
        follow.touchBegan()
        follow.touchSettled()
        XCTAssertNotEqual(follow.turn, idle)
        // The end of a scroll the player made itself is not a touch.
        let settled = follow
        follow.touchSettled()
        XCTAssertEqual(follow, settled)
    }

    func testARestingFingerHoldsOffGoingBackWithoutLeavingFollow() {
        var follow = TranscriptFollow()
        follow.touchBegan(browses: false)
        XCTAssertTrue(follow.isFollowing)
        XCTAssertTrue(follow.isTouched)
        follow = browsing()
        follow.touchBegan(browses: false)
        XCTAssertFalse(follow.mayReturnAlone(currentVisible: false, isPlaying: true, hasReadingFocus: false))
        follow.touchSettled()
        XCTAssertTrue(follow.mayReturnAlone(currentVisible: false, isPlaying: true, hasReadingFocus: false))
    }

    func testReadableNeedsHalfARowOrOneLineOfATallOne() {
        func readable(_ top: Double, _ bottom: Double) -> Bool {
            TranscriptFollow.isReadable(top: top, bottom: bottom, visibleTop: 0, visibleBottom: 300)
        }
        XCTAssertTrue(readable(0, 60))
        XCTAssertTrue(readable(-30, 30))
        XCTAssertFalse(readable(-31, 29))
        XCTAssertFalse(readable(300, 360))
        XCTAssertFalse(readable(-80, -20))
        XCTAssertTrue(readable(256, 700))
        XCTAssertFalse(readable(257, 700))
        XCTAssertFalse(readable(10, 10))
    }

    // MARK: The drawer

    func testRestingWakesOnAnyTouchAndReadingOnlyFromItsHandle() {
        var drawer = PlayerDrawer()
        drawer.rest()
        XCTAssertEqual(drawer.position, .resting)
        XCTAssertEqual(drawer.progress, 1)
        drawer.wake()
        XCTAssertEqual(drawer.position, .controls)
        XCTAssertEqual(drawer.progress, 0)
        drawer.setReading(true)
        drawer.wake()
        drawer.rest()
        XCTAssertEqual(drawer.position, .reading)
        drawer.setReading(false)
        XCTAssertTrue(drawer.showsControls)
    }

    func testPullFollowsTheFingerAndSettlesBothWays() {
        var drawer = PlayerDrawer()
        drawer.hold(translation: 75, height: 300)
        XCTAssertEqual(drawer.progress, 0.25)
        drawer.rest()
        XCTAssertTrue(drawer.showsControls, "Held controls do not step aside.")
        drawer.release(translation: 75, velocity: 0, height: 300)
        XCTAssertTrue(drawer.showsControls)
        XCTAssertEqual(drawer.progress, 0)

        drawer.hold(translation: 40, height: 300)
        drawer.release(translation: 40, velocity: 900, height: 300)
        XCTAssertEqual(drawer.position, .reading, "A flick down is enough.")

        drawer.hold(translation: -20, height: 300)
        drawer.release(translation: -20, velocity: 0, height: 300)
        XCTAssertEqual(drawer.position, .reading)
        drawer.hold(translation: -90, height: 300)
        drawer.release(translation: -90, velocity: 0, height: 300)
        XCTAssertTrue(drawer.showsControls)
    }

    func testPullStaysWithinTheDrawerAndACancelledOnePutsItBack() {
        var drawer = PlayerDrawer()
        drawer.hold(translation: -50, height: 300)
        XCTAssertEqual(drawer.progress, 0)
        drawer.hold(translation: 900, height: 300)
        XCTAssertEqual(drawer.progress, 1)
        drawer.cancelHold()
        XCTAssertEqual(drawer, PlayerDrawer())
        drawer.release(translation: 200, velocity: 0, height: 300)
        XCTAssertEqual(drawer, PlayerDrawer(), "A release after a cancel does nothing.")
        drawer.hold(translation: 50, height: 0)
        XCTAssertEqual(drawer, PlayerDrawer())
    }

    // MARK: Volume keys

    func testVolumeKeysAreAnsweredByExactlyOneIndicator() {
        XCTAssertEqual(VolumeFeedback(rowShown: true, sceneActive: true, attached: true), .app)
        XCTAssertEqual(VolumeFeedback(rowShown: false, sceneActive: true, attached: true), .system)
        XCTAssertEqual(VolumeFeedback(rowShown: true, sceneActive: false, attached: true), .system)
        XCTAssertEqual(VolumeFeedback(rowShown: true, sceneActive: true, attached: false), .system)
    }
}
