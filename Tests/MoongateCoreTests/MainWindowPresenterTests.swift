import AppKit
import XCTest
@testable import Moongate

/// Records window calls without ever putting a window on screen.
private final class FakeWindow: NSWindow {
    var fakeVisible = true
    var fakeMiniaturized = false
    var fakeFullScreen = false
    var calls: [String] = []

    override var isVisible: Bool { fakeVisible }
    override var isMiniaturized: Bool { fakeMiniaturized }
    override var styleMask: NSWindow.StyleMask {
        get { fakeFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
        set { super.styleMask = newValue }
    }
    override func orderOut(_ sender: Any?) { calls.append("orderOut"); fakeVisible = false }
    override func toggleFullScreen(_ sender: Any?) { calls.append("toggleFullScreen") }
    override func deminiaturize(_ sender: Any?) {
        calls.append("deminiaturize"); fakeMiniaturized = false; fakeVisible = true
    }
    override func makeKeyAndOrderFront(_ sender: Any?) { calls.append("front"); fakeVisible = true }
}

@MainActor
final class MainWindowPresenterTests: XCTestCase {
    private var activations = 0
    private lazy var presenter = MainWindowPresenter(activateApp: { [unowned self] in activations += 1 })
    private lazy var window: FakeWindow = {
        let window = FakeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        presenter.attach(window)
        return window
    }()

    private func nextMainTurn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    func testHideOrdersOutAndShowBringsTheSameWindowBack() {
        window.calls = []
        presenter.hide()
        XCTAssertEqual(window.calls, ["orderOut"])
        XCTAssertTrue(presenter.isHidden)

        presenter.show(openScene: { XCTFail("The existing window must be reused") })
        XCTAssertEqual(window.calls, ["orderOut", "front"])
        XCTAssertFalse(presenter.isHidden)
        XCTAssertEqual(activations, 1)
    }

    func testMiniaturizedWindowIsRestoredFirst() {
        window.fakeMiniaturized = true
        window.fakeVisible = false
        XCTAssertFalse(presenter.isHidden)
        presenter.show()
        XCTAssertEqual(window.calls, ["deminiaturize", "front"])
    }

    func testFullScreenWindowLeavesFullScreenBeforeHiding() async {
        window.fakeFullScreen = true
        presenter.hide()
        presenter.hide()
        XCTAssertEqual(window.calls, ["toggleFullScreen"], "A second close during the transition does nothing")

        window.fakeFullScreen = false
        presenter.windowDidExitFullScreen()
        await nextMainTurn()
        XCTAssertEqual(window.calls, ["toggleFullScreen", "orderOut"])

        presenter.show()
        presenter.windowDidExitFullScreen()
        await nextMainTurn()
        XCTAssertFalse(presenter.isHidden, "Leaving full screen by hand does not hide the window")
    }

    func testShowOrAFailedTransitionCancelsThePendingHide() async {
        window.fakeFullScreen = true
        presenter.hide()
        presenter.windowDidExitFullScreen()
        presenter.show()
        await nextMainTurn()
        XCTAssertFalse(window.calls.contains("orderOut"))

        presenter.hide()
        presenter.windowDidFailToExitFullScreen()
        presenter.windowDidExitFullScreen()
        await nextMainTurn()
        XCTAssertFalse(window.calls.contains("orderOut"))
    }

    func testDockClick() {
        XCTAssertTrue(
            MainWindowPresenter(activateApp: {}).handleReopen(hasVisibleWindows: false),
            "Without a window SwiftUI creates one"
        )
        _ = window
        XCTAssertTrue(presenter.handleReopen(hasVisibleWindows: true))
        presenter.hide()
        XCTAssertFalse(presenter.handleReopen(hasVisibleWindows: true),
                       "Settings may be open while the main window is hidden")
        XCTAssertFalse(presenter.isHidden)

        window.fakeVisible = false
        window.fakeMiniaturized = true
        XCTAssertFalse(presenter.handleReopen(hasVisibleWindows: false))
        XCTAssertFalse(window.fakeMiniaturized)
    }

    func testShowOpensTheSceneWhenThereIsNoWindow() {
        var opened = 0
        MainWindowPresenter(activateApp: {}).show(openScene: { opened += 1 })
        XCTAssertEqual(opened, 1)
    }

    func testCloseButtonHidesAndNeverCloses() {
        let coordinator = WindowAccessor.Coordinator()
        coordinator.adopt(window)
        XCTAssertTrue(window.delegate === coordinator)
        XCTAssertFalse(coordinator.windowShouldClose(window))
        XCTAssertEqual(window.calls, ["orderOut"])
        XCTAssertFalse(AppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }
}
