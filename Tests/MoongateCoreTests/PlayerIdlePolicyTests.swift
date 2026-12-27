
import AppKit
import XCTest
@testable import Moongate

final class PlayerIdlePolicyTests: XCTestCase {
    @MainActor
    func testPlayingPictureIdlesAndWakesOnMovement() {
        let model = PlayerControlsModel()
        model.playback(hasPicture: true, playing: true, now: 10)
        model.expire(now: 12.499)
        XCTAssertTrue(model.isVisible)
        model.expire(now: 12.5)
        XCTAssertFalse(model.isVisible)
        model.expire(now: 18)
        XCTAssertFalse(model.isVisible)
        model.moved(to: .zero, now: 19)
        XCTAssertTrue(model.isVisible)
        model.playback(hasPicture: false, playing: true, now: 20)
        model.expire(now: 25)
        XCTAssertTrue(model.isVisible)
        model.playback(hasPicture: true, playing: true, now: 26)
        model.expire(now: 29)
        XCTAssertFalse(model.isVisible)
        model.wake(now: 30)
        XCTAssertTrue(model.isVisible)
    }

    func testSoftwareIdleUsesOnlyTheReadyLayerPictureAndNotItsLetterbox() throws {
        let view = CGRect(x: 0, y: 0, width: 800, height: 500)
        let portrait = CGRect(x: 260, y: 0, width: 280, height: 500)
        XCTAssertNil(SoftwareVideoView.transportRect(portrait, within: view, readyToDisplay: false))
        let picture = try XCTUnwrap(SoftwareVideoView.transportRect(portrait, within: view, readyToDisplay: true))
        XCTAssertTrue(picture.contains(CGPoint(x: 400, y: 240)))
        XCTAssertFalse(picture.contains(CGPoint(x: 40, y: 240)), "The black pillar is not a software video hit")
        XCTAssertNil(SoftwareVideoView.transportRect(.zero, within: view, readyToDisplay: true))
        XCTAssertNil(SoftwareVideoView.transportRect(portrait.offsetBy(dx: 800, dy: 0), within: view, readyToDisplay: true))
    }

    @MainActor
    func testTheSubtitleGivesWayWhileALineIsPreviewed() {
        let model = PlayerControlsModel()
        model.playback(hasPicture: true, playing: true, now: 0)
        XCTAssertFalse(model.previewing)
        model.hold(.preview, true, now: 1)
        XCTAssertTrue(model.previewing)
        model.expire(now: 10)
        XCTAssertTrue(model.isVisible)
        model.hold(.preview, false, now: 11)
        XCTAssertFalse(model.previewing)
        model.hold(.preview, true, now: 12)
        model.reset(now: 13)
        XCTAssertFalse(model.previewing, "Full screen or another video must not leave the subtitle hidden")
    }

    @MainActor
    func testInteractionRestartsClockAfterLastHold() {
        let model = PlayerControlsModel()
        model.playback(hasPicture: true, playing: true, now: 10)
        model.hold(.hover, true, now: 12)
        model.hold(.drag, true, now: 13)
        model.hold(.hover, false, now: 15)
        model.expire(now: 23)
        XCTAssertTrue(model.isVisible)
        model.hold(.drag, false, now: 24)
        model.expire(now: 26.499)
        XCTAssertTrue(model.isVisible)
        model.expire(now: 26.5)
        XCTAssertFalse(model.isVisible)
        model.reset(now: 30)
        XCTAssertTrue(model.isVisible)
        XCTAssertEqual(model.deadline, 32.5)
    }

    @MainActor
    func testOnlyVisibleOwnerCanRequestFullscreenTransition() {
        let owner = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let model = PlayerWindowModel(defaults: .standard, showMainWindow: {})
        model.attach(owner)
        model.windowWillChangeFullScreen(other)
        XCTAssertFalse(model.isChangingFullScreen)
        model.requestFullScreenToggle(in: owner)
        XCTAssertFalse(model.isChangingFullScreen)
        model.windowWillChangeFullScreen(owner)
        XCTAssertTrue(model.isChangingFullScreen)
        model.windowDidChangeFullScreen(other)
        XCTAssertTrue(model.isChangingFullScreen)
        model.windowDidChangeFullScreen(owner)
        XCTAssertFalse(model.isChangingFullScreen)

        var transition = PlayerFullScreenTransition()
        transition.requested(at: 10)
        XCTAssertTrue(transition.isActive(at: 10.2))
        XCTAssertFalse(transition.isActive(at: 10.4), "A refused native request must not lose later clicks")
        transition.observedWillChange(at: 10.25)
        XCTAssertTrue(transition.isActive(at: 14))
        XCTAssertFalse(transition.isActive(at: 23))
        transition.finish()
        XCTAssertFalse(transition.isActive(at: 14))
    }
}
