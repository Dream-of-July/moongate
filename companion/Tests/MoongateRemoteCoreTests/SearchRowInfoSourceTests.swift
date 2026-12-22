import Foundation
import XCTest

final class SearchRowInfoSourceTests: XCTestCase {
    func testSearchRowsExposeIndependentInfoAndKeepTheirExistingPrimaryAction() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let views = companion.appendingPathComponent("iOS/MoongateCompanion/Views")
        let cards = try String(contentsOf: views.appendingPathComponent("Cards.swift"), encoding: .utf8)
        let tabs = try String(contentsOf: views.appendingPathComponent("MainTabs.swift"), encoding: .utf8)
        let start = try XCTUnwrap(cards.range(of: "struct ItemRow: View"))
        let stop = try XCTUnwrap(cards[start.upperBound...].range(of: "// MARK: - Shelf"))
        let row = String(cards[start.lowerBound..<stop.lowerBound])

        XCTAssertTrue(row.contains("openButton\n            if let opener { infoButton(opener) }"),
                      "Search should expose an independent visible Info control, including on offline results.")
        XCTAssertTrue(row.contains("opener?.open(item, from: sourceID, model: model)"))
        XCTAssertTrue(row.contains("opener.showInfo(item, from: sourceID)"))
        XCTAssertEqual(row.components(separatedBy: ".buttonStyle(.plain)").count - 1, 2,
                       "Each sibling keeps local List hit testing instead of a row-wide automatic Button style.")
        XCTAssertTrue(row.contains(#"Image(systemName: "info.circle")"#))
        XCTAssertTrue(row.contains(".frame(minWidth: ControlMetrics.height, minHeight: ControlMetrics.height)"))
        XCTAssertTrue(row.contains(#".accessibilityLabel("信息：\(item.title)")"#))
        XCTAssertTrue(row.contains(#".accessibilityIdentifier("\(sourceID).info")"#))
        XCTAssertTrue(row.contains("VStackLayout(alignment: .leading, spacing: 8)"))
        XCTAssertTrue(row.contains(".contextMenu { ItemMenu(item: item, sourceID: sourceID) }"))
        XCTAssertTrue(tabs.contains(#"ItemRow(item: item, sourceID: "search.results.\(item.id)")"#))
        XCTAssertTrue(tabs.contains(#"ItemRow(item: item, sourceID: "search.recent.\(item.id)")"#))
        XCTAssertTrue(tabs.contains(".sheet(item: $opener.info)"))
    }
}
