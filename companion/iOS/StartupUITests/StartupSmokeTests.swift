import XCTest

final class StartupSmokeTests: XCTestCase {
    @MainActor
    func testFreshInstallShowsWelcomeAndEmptyLibrary() {
        continueAfterFailure = false

        let app = XCUIApplication()
        app.launchArguments = []
        app.launchEnvironment = [:]
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        let welcome = app.staticTexts["欢迎使用月之门"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 15), "The normal first-run Welcome did not render.")
        XCTAssertTrue(welcome.isHittable)

        let skip = app.buttons["跳过"]
        XCTAssertTrue(skip.isHittable)
        skip.tap()
        XCTAssertTrue(welcome.waitForNonExistence(timeout: 10), "Welcome did not dismiss.")

        let libraryTab = app.tabBars.buttons["资料库"]
        XCTAssertTrue(libraryTab.wait(for: \.isHittable, toEqual: true, timeout: 10), "The Library tab was not accessible after Welcome.")
        XCTAssertFalse(libraryTab.isSelected, "The fresh app should start on Home, not Library.")
        libraryTab.tap()
        XCTAssertTrue(libraryTab.wait(for: \.isSelected, toEqual: true, timeout: 10), "Library was not selected.")
        let libraryNavigation = app.navigationBars["资料库"]
        XCTAssertTrue(libraryNavigation.waitForExistence(timeout: 10), "The distinct Library navigation bar did not render.")

        let emptyLibrary = app.staticTexts["还没有视频"]
        XCTAssertTrue(emptyLibrary.waitForExistence(timeout: 10), "The unpaired app did not open its empty Library.")
        XCTAssertTrue(emptyLibrary.isHittable)
        XCTAssertEqual(app.state, .runningForeground)
    }
}
