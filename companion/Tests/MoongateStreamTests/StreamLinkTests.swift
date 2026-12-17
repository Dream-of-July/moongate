import XCTest
@testable import MoongateStream

final class StreamLinkTests: XCTestCase {
    func testPlaybackAndPrivacy() throws {
        let signed = "https://example.org/clip.M3U8?piece=a%2Fb#time"
        XCTAssertEqual(StreamLink.parse(" \(signed)\n")?.absoluteString, signed)
        XCTAssertTrue(StreamLink.native(try XCTUnwrap(StreamLink.parse(signed))))
        XCTAssertFalse(StreamLink.native(try XCTUnwrap(StreamLink.parse("https://example.org/watch?v=abc"))))
        for text in ["", "http://example.org", "file:///tmp/video", "javascript:alert(1)", "https://user:pass@example.org", "https://a.org https://b.org"] {
            XCTAssertNil(StreamLink.parse(text))
        }
    }
}
