import XCTest
@testable import MoongateRemoteCore

final class PictureSubtitleLayoutTests: XCTestCase {
    func testTextIsSetAgainstTheShorterSide() {
        let wide = PictureSubtitleLayout(width: 1920, height: 1080)
        XCTAssertEqual(wide.mainFontSize, 97)
        XCTAssertEqual(wide.secondaryFontSize, 70, "The original under a translation is smaller")
        XCTAssertEqual(wide.maxWidth, 1690)
        XCTAssertEqual(wide.bottomMargin, 65)
        // A portrait video gets the same size of text, not one twice as big.
        let tall = PictureSubtitleLayout(width: 1080, height: 1920)
        XCTAssertEqual(tall.mainFontSize, wide.mainFontSize)
        XCTAssertEqual(tall.maxWidth, 950)
    }

    func testThePersonsSubtitleSizeApplies() {
        XCTAssertEqual(PictureSubtitleLayout(width: 1920, height: 1080, scale: 1.25).mainFontSize, 122)
        XCTAssertEqual(PictureSubtitleLayout(width: 1920, height: 1080, scale: 0.8).mainFontSize, 78)
    }

    func testAnOddPictureStillGetsReadableText() {
        let tiny = PictureSubtitleLayout(width: 0, height: 0)
        XCTAssertGreaterThanOrEqual(tiny.mainFontSize, 8)
        XCTAssertGreaterThanOrEqual(tiny.secondaryFontSize, 6)
        XCTAssertGreaterThan(tiny.maxWidth, 0)
    }
}
