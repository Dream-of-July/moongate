import AppKit
import AVFoundation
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

        XCTAssertFalse(presenter.isOnScreen)
        presenter.registerSceneOpener { XCTFail("The existing window must be reused") }
        presenter.show()
        XCTAssertTrue(presenter.isOnScreen)
        XCTAssertEqual(window.calls, ["orderOut", "front"])
        XCTAssertFalse(presenter.isHidden)
        XCTAssertEqual(activations, 1)
    }

    func testMiniaturizedWindowIsRestoredFirst() {
        window.fakeMiniaturized = true
        window.fakeVisible = false
        XCTAssertFalse(presenter.isHidden)
        XCTAssertFalse(presenter.isOnScreen)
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

    func testOnlySettingsRestoredAtLaunchStillLeadsToTheMainWindow() {
        let presenter = MainWindowPresenter(activateApp: {})
        XCTAssertTrue(presenter.handleReopen(hasVisibleWindows: false), "SwiftUI creates it by itself")

        var opened = 0
        presenter.registerSceneOpener { opened += 1 }
        XCTAssertEqual(opened, 0)
        XCTAssertFalse(presenter.handleReopen(hasVisibleWindows: true))
        XCTAssertEqual(opened, 1, "Dock")
        presenter.show()
        XCTAssertEqual(opened, 2, "Notification")
    }

    func testARequestBeforeAnySceneExistsIsKept() {
        let early = MainWindowPresenter(activateApp: {})
        early.show()
        var opened = 0
        early.registerSceneOpener { opened += 1 }
        early.registerSceneOpener { opened += 1 }
        XCTAssertEqual(opened, 1)

        let attached = MainWindowPresenter(activateApp: {})
        attached.show()
        attached.attach(window)
        attached.registerSceneOpener { XCTFail("The window is already there") }
    }

    func testClosingWhileEnteringFullScreenWaitsForTheTransition() async {
        _ = window
        presenter.windowWillEnterFullScreen()
        window.fakeFullScreen = true
        presenter.hide()
        XCTAssertEqual(window.calls, [], "AppKit ignores a toggle during the transition")
        presenter.windowDidEnterFullScreen()
        await nextMainTurn()
        XCTAssertEqual(window.calls, ["toggleFullScreen"])
        presenter.windowWillExitFullScreen()
        window.fakeFullScreen = false
        presenter.windowDidExitFullScreen()
        await nextMainTurn()
        XCTAssertEqual(window.calls, ["toggleFullScreen", "orderOut"])

        // Nothing is left over for the next, ordinary visit to full screen.
        presenter.show()
        window.calls = []
        presenter.windowWillEnterFullScreen()
        presenter.windowDidEnterFullScreen()
        await nextMainTurn()
        presenter.windowWillExitFullScreen()
        presenter.windowDidExitFullScreen()
        await nextMainTurn()
        XCTAssertEqual(window.calls, [])
    }

    /// The player is a window of its own (12-16): hiding the main window,
    /// and showing it again, leaves the video playing.
    func testHidingTheMainWindowLeavesThePlayerPlaying() throws {
        let suite = "MainWindowPresenterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = PlaybackSession(defaults: defaults)
        session.setVideo(URL(fileURLWithPath: "/nonexistent.mp4"), hasBurnedSubtitles: false)
        let view = PlayerSurfaceView(frame: .zero)
        view.player = session.player
        NativeVideoPlayer.Coordinator().handle(UUID(), in: view, onHandled: { _ in })
        let player = try XCTUnwrap(view.player)
        XCTAssertEqual(player.rate, 1)
        _ = window
        presenter.hide()
        XCTAssertEqual(player.rate, 1, "The player window is still on screen")
        presenter.show()
        XCTAssertEqual(player.rate, 1)
        let session_ = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Sources/Moongate/Player/PlaybackSession.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(session_.contains("MainWindowPresenter.didHide"), "Nothing pauses on it")
    }

    /// D2 (12-16): the app is dark whatever the system's appearance, and a
    /// window, the main one or any other, inherits it without setting its own.
    func testTheAppIsDarkAndEveryWindowInheritsIt() {
        let app = NSApplication.shared
        let before = app.appearance
        defer { app.appearance = before }
        AppAppearance.apply(to: app)
        XCTAssertEqual(app.appearance?.name, .darkAqua)
        AppAppearance.apply(to: app)
        XCTAssertEqual(app.appearance?.name, .darkAqua, "Applying again changes nothing")

        let coordinator = WindowAccessor.Coordinator()
        coordinator.adopt(window)
        XCTAssertNil(window.appearance, "The main window sets none of its own")
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)

        let settings = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true
        )
        settings.isReleasedWhenClosed = false
        XCTAssertNil(settings.appearance)
        XCTAssertEqual(settings.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua,
                       "Settings and every other window are dark too")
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
