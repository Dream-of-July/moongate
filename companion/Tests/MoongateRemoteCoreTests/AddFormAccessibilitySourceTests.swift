import Foundation
import XCTest

final class AddFormAccessibilitySourceTests: XCTestCase {
    func testAccessibilitySizesGiveTheLinkFieldFullWidthAndHeight() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/Views/AddLinkSheet.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("typeSize.isAccessibilitySize ? [.large] : [.medium, .large]"))
        XCTAssertTrue(source.contains(".presentationDetents(availableDetents, selection: selectedDetent)"))

        let field = try XCTUnwrap(source.range(of: "private var field: some View {"))
        let end = try XCTUnwrap(source[field.upperBound...].range(of: "static let iconWidth"))
        let fieldSource = source[field.upperBound..<end.lowerBound]
        XCTAssertTrue(fieldSource.contains("AnyLayout(VStackLayout(alignment: .leading"))
        XCTAssertTrue(fieldSource.contains("AnyLayout(HStackLayout(alignment: .center"))
        XCTAssertEqual(fieldSource.components(separatedBy: "TextField(").count - 1, 1, "Switch layouts without replacing the focused field.")
        XCTAssertTrue(fieldSource.contains(".focused($editing)"))
        XCTAssertTrue(fieldSource.contains("minWidth: ControlMetrics.height, minHeight: ControlMetrics.height"))
        XCTAssertTrue(fieldSource.contains("PasteControl { strings in paste(strings) }"))
        XCTAssertTrue(fieldSource.contains(".accessibilityLabel(\"粘贴链接\")"))
    }
}
