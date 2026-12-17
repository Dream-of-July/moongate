import XCTest
@testable import MoongateRemoteCore

final class HeroPreviewTests: XCTestCase {
    private func conditions(
        current: Bool = true, online: Bool = true, local: Bool = true, canPlay: Bool = true,
        lowPower: Bool = false, reduceMotion: Bool = false, playing: Bool = false, active: Bool = true
    ) -> HeroPreviewPolicy.Conditions {
        .init(isCurrentPage: current, isOnline: online, isOnLocalNetwork: local, canPlay: canPlay,
              isLowPower: lowPower, reducesMotion: reduceMotion, isPlayingSomething: playing, isActive: active)
    }

    func testThePageInFrontMovesOnlyWhenNothingSpeaksAgainstIt() {
        XCTAssertTrue(HeroPreviewPolicy.plays(conditions()))
        XCTAssertFalse(HeroPreviewPolicy.plays(conditions(current: false)))
        XCTAssertFalse(HeroPreviewPolicy.plays(conditions(online: false)))
        XCTAssertFalse(HeroPreviewPolicy.plays(conditions(local: false)), "no mobile data or relay for a preview")
        XCTAssertFalse(HeroPreviewPolicy.plays(conditions(canPlay: false)))
        XCTAssertFalse(HeroPreviewPolicy.plays(conditions(lowPower: true)))
        XCTAssertFalse(HeroPreviewPolicy.plays(conditions(reduceMotion: true)))
        XCTAssertFalse(HeroPreviewPolicy.plays(conditions(playing: true)), "a video open or in the bar keeps the page still")
        XCTAssertFalse(HeroPreviewPolicy.plays(conditions(active: false)))
    }

    func testPagesTurnByThemselvesOnlyUntilSomeoneTouchesThem() {
        XCTAssertTrue(HeroPreviewPolicy.advances(touched: false, reducesMotion: false, voiceOver: false, isPlayingSomething: false, pages: 3))
        XCTAssertFalse(HeroPreviewPolicy.advances(touched: true, reducesMotion: false, voiceOver: false, isPlayingSomething: false, pages: 3))
        XCTAssertFalse(HeroPreviewPolicy.advances(touched: false, reducesMotion: true, voiceOver: false, isPlayingSomething: false, pages: 3))
        XCTAssertFalse(HeroPreviewPolicy.advances(touched: false, reducesMotion: false, voiceOver: true, isPlayingSomething: false, pages: 3))
        XCTAssertFalse(HeroPreviewPolicy.advances(touched: false, reducesMotion: false, voiceOver: false, isPlayingSomething: true, pages: 3))
        XCTAssertFalse(HeroPreviewPolicy.advances(touched: false, reducesMotion: false, voiceOver: false, isPlayingSomething: false, pages: 1))
    }

    func testThePreviewStartsWhereWatchingWouldPickUpElseASixthIn() {
        XCTAssertEqual(HeroPreviewPolicy.startTime(resume: 600, duration: 3600), 600)
        XCTAssertEqual(HeroPreviewPolicy.startTime(resume: nil, duration: 3600), 600)
        XCTAssertEqual(HeroPreviewPolicy.startTime(resume: 0, duration: 3600), 600)
        // Too close to the end for a whole preview: a sixth in instead.
        XCTAssertEqual(HeroPreviewPolicy.startTime(resume: 3590, duration: 3600), 600)
        XCTAssertEqual(HeroPreviewPolicy.startTime(resume: nil, duration: 90), 0)
    }

    func testOnlyAddressesInsideThisNetworkCountAsLocal() {
        for local in ["192.168.1.20:53167", "10.0.0.4:1", "172.20.3.1:443", "127.0.0.1:4433",
                      "169.254.10.2:9", "[fe80::1%en0]:5000", "[fd12:3456::1]:80", "[::1]:22"] {
            XCTAssertTrue(HeroPreviewPolicy.isLocalAddress(local), local)
        }
        for remote in ["8.8.8.8:53", "172.32.0.1:1", "[2001:db8::1]:443", "https://relay.example.com/",
                       "", "300.1.1.1:2", "use1-1.relay.n0.iroh.iroh.link"] {
            XCTAssertFalse(HeroPreviewPolicy.isLocalAddress(remote), remote)
        }
    }
}
