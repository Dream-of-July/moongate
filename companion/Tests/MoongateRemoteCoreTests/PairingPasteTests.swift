import XCTest
import MoongateRemoteCore

final class PairingPasteTests: XCTestCase {
    func testExplicitPasteUsesFirstValidatedInviteAndTrimsOuterWhitespace() {
        let first = PairingInvite(ticket: "offline-fixture-one", code: "AB12", hostName: "Synthetic Mac",
                                  expiresAt: Date(timeIntervalSince1970: 2_000_000_000))
        let second = PairingInvite(ticket: "offline-fixture-two", code: "CD34", hostName: "Second Synthetic Mac",
                                   expiresAt: Date(timeIntervalSince1970: 2_000_000_000))
        let firstURL = first.url
        let selected = PairingInvite.firstPastedURL(in: ["note", "  \n\(firstURL)\t", second.url])
        XCTAssertEqual(selected, firstURL)
        XCTAssertEqual(selected.flatMap(PairingInvite.init(url:)), first)
    }

    func testExplicitPasteRejectsNonPairingAndMalformedStringsWithoutOpeningThem() {
        XCTAssertNil(PairingInvite.firstPastedURL(in: ["https://example.invalid/", "note", "moongate://pair?d=bad!"]))
    }

    func testEmptyAndWhitespaceOnlyPasteProvideNoInvite() {
        XCTAssertNil(PairingInvite.firstPastedURL(in: []))
        XCTAssertNil(PairingInvite.firstPastedURL(in: ["", " \t\n "]))
    }
}
