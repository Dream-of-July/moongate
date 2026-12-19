import XCTest
import MoongateStream

final class SpeechAssetInstallGateTests: XCTestCase {
    func testAbsentAndCancelledBeforeClaimNeverOwnWorkAndAllowRetry() throws {
        var gate = SpeechAssetInstallGate()
        XCTAssertNil(gate.ticket)
        XCTAssertNil(gate.begin(language: ""))

        let original = try XCTUnwrap(gate.begin(language: "en-US"))
        XCTAssertNil(gate.begin(language: "en-US"))
        XCTAssertFalse(gate.claim(original, language: "en-US", cancelled: true))
        XCTAssertNil(gate.ticket)
        XCTAssertFalse(gate.owns(original, language: "en-US", cancelled: false))

        let retry = try XCTUnwrap(gate.begin(language: "en-US"))
        XCTAssertNotEqual(retry.id, original.id)
        XCTAssertTrue(gate.claim(retry, language: "en-US", cancelled: false))
    }

    func testClearOrLanguageSwitchMakesOldCallbacksUnableToAffectNewOwner() throws {
        var gate = SpeechAssetInstallGate()
        let first = try XCTUnwrap(gate.begin(language: "en-US"))
        XCTAssertTrue(gate.claim(first, language: "en-US", cancelled: false))
        XCTAssertFalse(gate.owns(first, language: "ja-JP", cancelled: false))
        XCTAssertFalse(gate.owns(first, language: "en-US", cancelled: true))
        gate.revoke()

        let other = try XCTUnwrap(gate.begin(language: "ja-JP"))
        XCTAssertFalse(gate.claim(first, language: "ja-JP", cancelled: true))
        XCTAssertTrue(gate.claim(other, language: "ja-JP", cancelled: false))
        gate.revoke()

        let latest = try XCTUnwrap(gate.begin(language: "en-US"))
        gate.finish(first)
        XCTAssertEqual(gate.ticket, latest)
        XCTAssertTrue(gate.claim(latest, language: "en-US", cancelled: false))
        XCTAssertFalse(gate.claim(latest, language: "en-US", cancelled: true))
        XCTAssertTrue(gate.owns(latest, language: "en-US", cancelled: false))
        gate.finish(latest)
        XCTAssertNil(gate.ticket)
    }
}
