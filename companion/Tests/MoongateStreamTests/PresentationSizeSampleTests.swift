import Foundation
import XCTest
@testable import MoongateStream

final class PresentationSizeSampleTests: XCTestCase {
    private final class Item {
        let url: URL
        var size: CGSize
        init(_ url: URL, _ size: CGSize) { self.url = url; self.size = size }
    }

    func testLatePortraitCannotReplaceTheCurrentWideItemEvenAtTheSameURL() throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/sample"))
        let old = Item(url, .init(width: 1080, height: 1920))
        let current = Item(url, .init(width: 1920, height: 1080))
        XCTAssertEqual(old.url, current.url)
        let receivedOldSample = PresentationSizeSample.read(from: old, current: current) {
            XCTFail("A retired item must not even read a sample")
            return old.size
        }
        XCTAssertNil(receivedOldSample)
        XCTAssertNil(PresentationSizeSample.read(from: old, current: nil) { old.size })
        XCTAssertEqual(PresentationSizeSample.read(from: current, current: current) { current.size }, current.size)

        // A callback only says that geometry changed. Read the current
        // presentation size, not an earlier value from the callback's thread.
        current.size = .init(width: 1080, height: 1920)
        XCTAssertEqual(PresentationSizeSample.read(from: current, current: current) { current.size },
                       .init(width: 1080, height: 1920))
    }

    func testIndefiniteOrEmptyPresentationCannotSupersedeTheKnownGeometry() {
        let item = NSObject()
        XCTAssertNil(PresentationSizeSample.read(from: item, current: item) { .zero })
        XCTAssertNil(PresentationSizeSample.read(from: item, current: item) { .init(width: CGFloat.infinity, height: 720) })
        XCTAssertNil(PresentationSizeSample.read(from: item, current: item) { .init(width: 1920, height: CGFloat.nan) })
    }
}
