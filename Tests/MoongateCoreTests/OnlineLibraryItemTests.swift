import XCTest
@testable import MoongateCore

final class OnlineLibraryItemTests: XCTestCase {
    func testOnlineItemsAreExplicitAndStayOutsideArtifactStorage() throws {
        var item = LibraryItem(title: "Test", source: LibrarySourceDescriptor(urlString: "https://example.org/test.mp4"))
        let old = try JSONEncoder().encode(item)
        XCTAssertNil(try JSONDecoder().decode(LibraryItem.self, from: old).onlinePlayback)
        item.onlinePlayback = true
        let restored = try JSONDecoder().decode(LibraryItem.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(restored.onlinePlayback, true)
        XCTAssertNil(restored.latestVersion)
        XCTAssertEqual(item, restored)
    }
}
