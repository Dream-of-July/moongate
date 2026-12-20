import AppKit
import Foundation
import XCTest

/// Opt-in, external application UI test. Never run on a personal Mac or a reused runner.
final class MacStockLibraryStartupTests: XCTestCase {
    private struct Copy: Sendable {
        let all, empty, detail, sort, grid, list: String
        static let rows: [Self] = [
            .init(all: "All Videos", empty: "No Videos Yet", detail: "Paste a link, or drag a video in.",
                  sort: "Sort By", grid: "Grid", list: "List"),
            .init(all: "全部视频", empty: "还没有视频", detail: "粘贴链接，或把视频拖进来。",
                  sort: "排序方式", grid: "网格", list: "列表"),
            .init(all: "全部影片", empty: "還沒有影片", detail: "貼上連結，或把影片拖進來。",
                  sort: "排序方式", grid: "格狀", list: "列表"),
        ]
    }

    @MainActor
    func testStagedStockAppSelectsLibraryAndItsListLayout() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        guard env["MOONGATE_ADMITTED_GITHUB_MAC_SMOKE"] == "1" else {
            XCTFail("Not admitted by the disposable GitHub macOS harness")
            return
        }

        let rootPath = try XCTUnwrap(env["MOONGATE_SMOKE_ROOT"])
        let revision = try XCTUnwrap(env["MOONGATE_SMOKE_REVISION"])
        XCTAssertTrue(revision.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil)
        let root = URL(fileURLWithPath: rootPath, isDirectory: true).resolvingSymlinksInPath()
        let stage = root.appendingPathComponent("staged", isDirectory: true)
        let appURL = stage.appendingPathComponent("月之门.app", isDirectory: true)
        XCTAssertEqual(appURL.resolvingSymlinksInPath().path, appURL.path)
        let bundle = try XCTUnwrap(Bundle(url: appURL))
        let bundleID = "com.moongate.app"
        XCTAssertEqual(bundle.bundleIdentifier, bundleID)
        XCTAssertEqual(bundle.object(forInfoDictionaryKey: "MoongateBuildRevision") as? String, revision)
        XCTAssertEqual(bundle.object(forInfoDictionaryKey: "MoongateBuildDirty") as? Bool, false)
        XCTAssertTrue(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty)
        if let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            XCTAssertEqual(registered.resolvingSymlinksInPath().path, appURL.path)
        }
        XCTAssertTrue(UserDefaults.standard.persistentDomain(forName: bundleID)?.isEmpty ?? true)
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        for name in ["月之门", "视频下载器"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: support.appendingPathComponent(name).path))
        }

        let app = XCUIApplication(url: appURL)
        app.launchArguments = ["-SUEnableAutomaticChecks", "NO"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8), "The real application did not reach foreground")
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        XCTAssertEqual(running.count, 1)
        XCTAssertEqual(running.first?.bundleURL?.resolvingSymlinksInPath().path, appURL.path)
        // Only terminate after positively proving the exact staged instance.
        defer { app.terminate() }

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 6), "The real main window did not appear")
        XCTAssertEqual(app.windows.count, 1)
        let toolbar = window.toolbars.firstMatch
        XCTAssertTrue(toolbar.waitForExistence(timeout: 4), "No native Window toolbar")
        XCTAssertEqual(window.toolbars.count, 1)
        // Observe only; clicking this would open pairing, which is not part of this test.
        let homeOnlyPhone = toolbar.buttons.matching(NSPredicate(format: "label == %@ OR identifier == %@", "iPhone", "iPhone")).firstMatch
        XCTAssertTrue(homeOnlyPhone.wait(for: \.isHittable, toEqual: true, timeout: 4),
                      "The Home-only toolbar did not settle")

        let matching = Copy.rows.flatMap { copy in
            sidebarRows(in: window, named: copy.all).map { (copy, $0) }
        }
        XCTAssertEqual(matching.count, 1, "The unique stock All Videos sidebar row was not hittable")
        let (copy, all) = try XCTUnwrap(matching.first)
        XCTAssertFalse(all.isSelected, "All Videos is not selected on the fresh Home window")
        let sort = toolbar.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR identifier == %@", copy.sort, copy.sort)).firstMatch
        XCTAssertFalse(sort.exists, "A fresh stock window should start on Home, not show the Library-only toolbar")
        all.click()
        XCTAssertTrue(all.wait(for: \.isSelected, toEqual: true, timeout: 4),
                      "The All Videos sidebar row must report selected, not just clicked")
        try verifyAllVideosSelected(in: window, named: copy.all)
        XCTAssertTrue(sort.wait(for: \.isHittable, toEqual: true, timeout: 4),
                      "The Library-specific native toolbar did not appear after selecting All Videos")
        XCTAssertTrue(homeOnlyPhone.wait(for: \.exists, toEqual: false, timeout: 4),
                      "Selecting All Videos did not leave Home")

        let empty = window.staticTexts.matching(NSPredicate(format: "label == %@", copy.empty)).firstMatch
        let detail = window.staticTexts.matching(NSPredicate(format: "label == %@", copy.detail)).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 4), "Loaded empty Library was not presented")
        XCTAssertTrue(detail.isHittable, "The normal empty Library explanation was not visible")

        let grid = try segment(copy.grid, in: toolbar)
        let list = try segment(copy.list, in: toolbar)
        XCTAssertEqual(selected(grid), true, "Expected the real Grid control selected on a fresh runner")
        XCTAssertEqual(selected(list), false)
        list.click()
        XCTAssertTrue(waitForSelection(of: list, selected: true), "List selection did not take")
        XCTAssertEqual(selected(grid), false)
        try verifyAllVideosSelected(in: window, named: copy.all)
        XCTAssertTrue(sort.isHittable)
        XCTAssertTrue(detail.isHittable)
    }

    @MainActor
    private func sidebarRows(in window: XCUIElement, named title: String) -> [XCUIElement] {
        // Require a real row under the sidebar outline/table. Nested grouping
        // rows cannot borrow a descendant's label or represent its selection.
        let outlines = window.descendants(matching: .outline).allElementsBoundByIndex
        let tables = window.descendants(matching: .table).allElementsBoundByIndex
        let rows = outlines.flatMap { $0.outlineRows.allElementsBoundByIndex }
            + tables.flatMap { $0.tableRows.allElementsBoundByIndex }
        let exactLabel = NSPredicate(format: "label == %@", title)
        return rows.filter { row in
            row.isHittable && row.outlineRows.count == 0 && row.tableRows.count == 0
                && (row.label == title || row.staticTexts.matching(exactLabel).count == 1)
        }
    }

    @MainActor
    private func verifyAllVideosSelected(in window: XCUIElement, named title: String) throws {
        // Re-resolve the exact localized leaf after each transition so an
        // element bound by an old row index cannot certify another filter.
        let matches = sidebarRows(in: window, named: title)
        XCTAssertEqual(matches.count, 1, "The exact All Videos row must still be present")
        let row = try XCTUnwrap(matches.first)
        XCTAssertTrue(row.isSelected, "Only the All Videos row's native selected state proves this destination")
    }

    @MainActor
    private func segment(_ title: String, in toolbar: XCUIElement) throws -> XCUIElement {
        let label = NSPredicate(format: "label == %@ OR identifier == %@", title, title)
        let matches = [XCUIElement.ElementType.button, .radioButton].flatMap { kind in
            toolbar.descendants(matching: kind).matching(label).allElementsBoundByIndex.filter(\.isHittable)
        }
        XCTAssertEqual(matches.count, 1, "The stock View selector did not expose a unique control")
        return try XCTUnwrap(matches.first)
    }

    @MainActor
    private func selected(_ element: XCUIElement) -> Bool? {
        if element.isSelected { return true }
        if let value = element.value as? NSNumber, value.doubleValue == 0 || value.doubleValue == 1 {
            return value.boolValue
        }
        if let value = element.value as? String, value == "0" || value == "1" { return value == "1" }
        if element.elementType == .radioButton { return element.isSelected }
        return nil  // Unsupported AX layout; never treat it as a verified selection.
    }

    @MainActor
    private func waitForSelection(of element: XCUIElement, selected state: Bool) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if selected(element) == state { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while Date() < deadline
        return false
    }
}
