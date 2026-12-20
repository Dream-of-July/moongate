
import Foundation
import XCTest
@testable import Moongate

final class PlayerIdlePolicyTests: XCTestCase {
    func testNativeBarRequiresFiveSecondsOnCertifiedPictureAndWakesOnMovement() {
        var policy = IdleTransportPolicy<Int>()
        func sample(_ point: Int, _ t: Double, hidden: Bool = false, protected: Bool = false,
                    picture: Bool = true, shown: Bool = false, keyboard: Bool = false)
            -> IdleTransportPolicy<Int>.Change
        {
            policy.sample(at: point, now: t, restSeconds: NativeTransportIdleDelay.seconds, isHidden: hidden,
                          protected: protected, keyboardWake: keyboard,
                          canCertifyPicture: picture, chromeShown: shown)
        }
        XCTAssertEqual(sample(5, 10), .unchanged)
        XCTAssertEqual(sample(5, 14.999), .unchanged)
        XCTAssertEqual(sample(5, 15), .hide)
        XCTAssertEqual(sample(5, 18, hidden: true), .unchanged)
        XCTAssertEqual(sample(6, 19, hidden: true), .show)
        XCTAssertEqual(sample(6, 25, picture: false), .unchanged)
        XCTAssertEqual(sample(6, 25, shown: true), .unchanged)
        XCTAssertEqual(sample(6, 25, hidden: true, keyboard: true), .show)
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

    func testInteractionRestartsClockButDoesNotOwnStockStyle() {
        var policy = IdleTransportPolicy<Int>()
        func sample(_ t: Double, hidden: Bool = false, protected: Bool = false)
            -> IdleTransportPolicy<Int>.Change
        {
            policy.sample(at: 5, now: t, restSeconds: NativeTransportIdleDelay.seconds, isHidden: hidden,
                          protected: protected, keyboardWake: false, canCertifyPicture: true, chromeShown: false)
        }
        XCTAssertEqual(sample(10), .unchanged)
        XCTAssertEqual(sample(15, protected: true), .unchanged)
        XCTAssertEqual(sample(19.999), .unchanged)
        XCTAssertEqual(sample(20), .hide)
        policy.suspend()
        XCTAssertEqual(sample(30), .unchanged)
        XCTAssertEqual(policy.resumeStock(isHidden: true), .show)
        XCTAssertEqual(policy.resumeStock(isHidden: false), .unchanged)
    }

    func testOnlyVisibleOwnerCanCertifyNativeFullscreenTransition() {
        XCTAssertEqual(NativeWindowTransportOwnership.transition(owner: 1, requesting: 1,
                       visible: true, changingFullScreen: false), false)
        XCTAssertEqual(NativeWindowTransportOwnership.transition(owner: 1, requesting: 1,
                       visible: true, changingFullScreen: true), true)
        XCTAssertNil(NativeWindowTransportOwnership.transition(owner: 2, requesting: 1,
                       visible: true, changingFullScreen: false))
        XCTAssertNil(NativeWindowTransportOwnership.transition(owner: 1, requesting: 1,
                       visible: false, changingFullScreen: false))

        var transition = PlayerFullScreenTransition()
        transition.requested(at: 10)
        XCTAssertTrue(transition.isActive(at: 10.2))
        XCTAssertFalse(transition.isActive(at: 10.4), "A refused native request must not lose later clicks")
        transition.observedWillChange(at: 10.25)
        XCTAssertTrue(transition.isActive(at: 14))
        XCTAssertNil(transition.idleStatus(at: 23),
                     "An expired native watchdog cannot certify an idle-style write without Did")
        transition.finish()
        XCTAssertFalse(transition.isActive(at: 14))
        XCTAssertEqual(transition.idleStatus(at: 23), false)
    }
}
