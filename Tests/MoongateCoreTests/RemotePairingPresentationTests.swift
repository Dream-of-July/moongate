import Foundation
import MoongateCore
@testable import MoongateRemoteHost
@testable import Moongate
import XCTest

/// What the iPhone popover and the Settings pairing sheet show, and where the
/// install guide they link to lives.
final class RemotePairingPresentationTests: XCTestCase {
    private let invite = RemoteHostController.Invite(
        url: "moongate://pair?x=1", expiresAt: Date(timeIntervalSince1970: 600)
    )

    // MARK: Popover mode

    func testWithNoPhonePairedThePopoverPairsStraightAway() {
        XCTAssertEqual(RemotePhonePanelMode(hasDevices: false, pairingChosen: false), .pairing)
        XCTAssertEqual(RemotePhonePanelMode(hasDevices: false, pairingChosen: true), .pairing)
    }

    func testWithAPhonePairedThePopoverListsThemUntilPairAnotherIsChosen() {
        XCTAssertEqual(RemotePhonePanelMode(hasDevices: true, pairingChosen: false), .devices)
        XCTAssertEqual(RemotePhonePanelMode(hasDevices: true, pairingChosen: true), .pairing)
    }

    // MARK: Pairing phase

    func testAProblemComesBeforeEverythingElse() {
        let phase = RemotePairingPhase(problem: .network, justPaired: "iPhone", invite: invite, inviteExpired: true)
        XCTAssertEqual(phase, .problem(.network))
        XCTAssertFalse(phase.showsSteps)
    }

    func testAJustPairedPhoneIsConfirmedWithoutTheSteps() {
        let phase = RemotePairingPhase(problem: nil, justPaired: "七月的 iPhone", invite: nil, inviteExpired: false)
        XCTAssertEqual(phase, .paired("七月的 iPhone"))
        XCTAssertFalse(phase.showsSteps)
        XCTAssertFalse(phase.canRetry)
    }

    func testAnOpenInviteShowsTheStepsAndTheCode() {
        let phase = RemotePairingPhase(problem: nil, justPaired: nil, invite: invite, inviteExpired: false)
        XCTAssertEqual(phase, .invite(invite))
        XCTAssertTrue(phase.showsSteps)
        XCTAssertFalse(phase.canRetry)
    }

    func testAnExpiredCodeOffersANewOne() {
        let phase = RemotePairingPhase(problem: nil, justPaired: nil, invite: nil, inviteExpired: true)
        XCTAssertEqual(phase, .expired)
        XCTAssertTrue(phase.showsSteps)
        XCTAssertTrue(phase.canRetry)
    }

    func testWithNothingYetItIsPreparing() {
        let phase = RemotePairingPhase(problem: nil, justPaired: nil, invite: nil, inviteExpired: false)
        XCTAssertEqual(phase, .preparing)
        XCTAssertTrue(phase.showsSteps)
    }

    func testOnlyProblemsThatCanClearOfferRetry() {
        XCTAssertTrue(RemotePairingPhase.problem(.notReady).canRetry)
        XCTAssertTrue(RemotePairingPhase.problem(.network).canRetry)
        XCTAssertFalse(RemotePairingPhase.problem(.anotherCopy).canRetry, "The other copy keeps the library")
        XCTAssertFalse(RemotePairingPhase.problem(.keychain).canRetry)
    }

    func testTimeLeftReadsAsMinutesAndSeconds() {
        let end = Date(timeIntervalSince1970: 600)
        XCTAssertEqual(RemotePairingPhase.remaining(until: end, now: Date(timeIntervalSince1970: 0)), "10:00")
        XCTAssertEqual(RemotePairingPhase.remaining(until: end, now: Date(timeIntervalSince1970: 540.5)), "1:00")
        XCTAssertEqual(RemotePairingPhase.remaining(until: end, now: Date(timeIntervalSince1970: 700)), "0:00")
    }

    // MARK: Install guide

    func testTheInstallGuideLinksToTheREADMEsIPhoneSectionInTheInterfaceLanguage() throws {
        XCTAssertEqual(
            RemoteInstallGuide.url(for: .en).absoluteString,
            "https://github.com/Dream-of-July/moongate#iphone"
        )
        XCTAssertEqual(
            RemoteInstallGuide.url(for: .zhHans).absoluteString,
            "https://github.com/Dream-of-July/moongate/blob/master/README.zh-Hans.md#iphone"
        )
        XCTAssertEqual(
            RemoteInstallGuide.url(for: .zhHant).absoluteString,
            "https://github.com/Dream-of-July/moongate/blob/master/README.zh-Hant.md#iphone"
        )
        // GitHub makes the anchor #iphone from a heading that reads exactly "iPhone".
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in ["README.md", "README.zh-Hans.md", "README.zh-Hant.md"] {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(text.contains("\n## iPhone\n"), "\(file) has no \"## iPhone\" section")
            XCTAssertTrue(text.contains("companion/iOS/MoongateCompanion.xcodeproj"), file)
        }
    }

    func testTheNewPairingCopyIsLocalizedInEveryLanguage() {
        for key in [L.Remote.stepInstall, L.Remote.stepScan, L.Remote.stepDone, L.Remote.pairAnother] {
            for language in ResolvedLanguage.allCases {
                XCTAssertNotEqual(LocalizedStrings.string(key, language: language), key, "\(language.rawValue) \(key)")
            }
        }
    }
}
