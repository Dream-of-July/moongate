import AppKit
import AVKit
import MediaPlayer
@testable import Moongate
import MoongateCore
import MoongateMobileCore
import SwiftUI
import XCTest

/// TV3a: the player page's keys, Esc, the folding sidebar, the Controls menu,
/// the merged subtitle button and Now Playing.
@MainActor
final class PlayerControlsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "PlayerControlsTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/Moongate/" + path), encoding: .utf8)
    }

    // MARK: Previous and Next Line

    func testPreviousLineRestartsTheLineBeingHeardAndThenGoesBack() {
        let starts: [Double] = [0, 5, 10, 15]
        XCTAssertEqual(LineStep.target(starts: starts, at: 7, forward: false), 1, "2 s in: this line again")
        XCTAssertEqual(LineStep.target(starts: starts, at: 5.5, forward: false), 0, "Just started: the one before")
        XCTAssertEqual(LineStep.target(starts: starts, at: 5, forward: false), 0)
        XCTAssertEqual(LineStep.target(starts: starts, at: 0.4, forward: false), 0, "The first line starts again")
        XCTAssertNil(LineStep.target(starts: starts, at: 0, forward: false), "Nothing before the beginning")
        XCTAssertEqual(LineStep.target(starts: starts, at: 7, forward: true), 2)
        XCTAssertEqual(LineStep.target(starts: starts, at: 10, forward: true), 3, "Already at a line: the next one")
        XCTAssertNil(LineStep.target(starts: starts, at: 16, forward: true), "Nothing after the last line")
        XCTAssertNil(LineStep.target(starts: [], at: 3, forward: true))
    }

    private final class Clock {
        var time: Double = 0
    }

    private func readySession() throws -> (PlaybackSession, Clock, AVPlayer) {
        let session = PlaybackSession(defaults: defaults)
        let clock = Clock()
        session.playerTime = { _ in clock.time }
        session.setVideo(URL(fileURLWithPath: "/nonexistent-controls.mp4"), hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 18.5)
        let cues = [0.0, 5, 10, 15].map { SubtitleDocument.Cue(start: $0, end: $0 + 4, original: "line \($0)") }
        session.setDocument(SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: cues))
        return (session, clock, try XCTUnwrap(session.player))
    }

    func testTheSessionStepsLinesSkipsAndPlaysOrPauses() throws {
        let (session, clock, player) = try readySession()
        XCTAssertTrue(session.canControlPlayback)
        XCTAssertTrue(session.canStepLines)

        clock.time = 7
        session.stepLine(forward: true)
        XCTAssertEqual(session.currentCueIndex, 2)
        clock.time = 7
        session.stepLine(forward: false)
        XCTAssertEqual(session.currentCueIndex, 1)

        clock.time = 1
        session.skip(by: 10)
        XCTAssertEqual(session.currentCueIndex, 2, "11 s")
        clock.time = 1
        session.skip(by: -10)
        XCTAssertEqual(session.currentCueIndex, 0, "Not before the beginning")
        clock.time = 18
        session.skip(by: 10)
        XCTAssertEqual(session.currentCueIndex, 3, "Not past the end")

        clock.time = 3
        session.togglePlayback()
        XCTAssertNotEqual(player.rate, 0, "Paused: Play")
        session.togglePlayback()
        XCTAssertEqual(player.rate, 0, "Playing: Pause")
    }

    func testSpeedIsTheDefaultRateAndCarriesToTheNextFile() throws {
        let (session, _, player) = try readySession()
        session.setSpeed(1.5)
        XCTAssertEqual(session.speed, 1.5)
        XCTAssertEqual(player.defaultRate, 1.5, "The system's speed menu shows the same speed")
        session.setVideo(URL(fileURLWithPath: "/nonexistent-controls-2.mp4"), hasBurnedSubtitles: false)
        XCTAssertEqual(session.player?.defaultRate, 1.5)
        session.setSpeed(0)
        XCTAssertEqual(session.speed, 1.5, "No speed of nothing")
    }

    func testNothingToControlWithoutAPicture() {
        let session = PlaybackSession(defaults: defaults)
        XCTAssertFalse(session.canControlPlayback)
        XCTAssertFalse(session.canStepLines)
        session.togglePlayback()
        session.skip(by: 10)
        session.stepLine(forward: true)
        XCTAssertNil(session.player)
    }

    // MARK: Space and Esc

    func testSpaceGivesWayToTextAndButtons() {
        let editable = NSTextView()
        let readOnly = NSTextView()
        readOnly.isEditable = false
        XCTAssertEqual(PlayerKeys.responder(editable), .textEditor)
        XCTAssertEqual(PlayerKeys.responder(readOnly), .other)
        XCTAssertEqual(PlayerKeys.responder(NSButton()), .control)
        XCTAssertEqual(PlayerKeys.responder(NSTableView()), .other, "The transcript's list")
        XCTAssertEqual(PlayerKeys.responder(AVPlayerView()), .other)
        XCTAssertEqual(PlayerKeys.responder(nil), .other)

        XCTAssertTrue(plays([]))
        XCTAssertTrue(plays(.capsLock), "Caps Lock is not a modifier for this")
        XCTAssertFalse(plays(responder: .textEditor))
        XCTAssertFalse(plays(responder: .control))
        XCTAssertFalse(plays(repeat: true), "Held down, it does not flicker")
        XCTAssertFalse(plays(.command))
        XCTAssertFalse(plays(.shift))
        XCTAssertFalse(plays(key: 36), "Return is not space")
    }

    private func plays(responder: PlayerKeys.Responder) -> Bool {
        PlayerKeys.spacePlaysOrPauses(keyCode: PlayerKeys.spaceKeyCode, modifiers: [], isRepeat: false, responder: responder)
    }

    private func plays(repeat isRepeat: Bool) -> Bool {
        PlayerKeys.spacePlaysOrPauses(keyCode: PlayerKeys.spaceKeyCode, modifiers: [], isRepeat: isRepeat, responder: .other)
    }

    private func plays(key: UInt16) -> Bool {
        PlayerKeys.spacePlaysOrPauses(keyCode: key, modifiers: [], isRepeat: false, responder: .other)
    }

    private func plays(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        PlayerKeys.spacePlaysOrPauses(keyCode: PlayerKeys.spaceKeyCode, modifiers: modifiers, isRepeat: false, responder: .other)
    }

    func testEscLeavesFullScreenBeforeClosingThePlayerWindow() throws {
        XCTAssertEqual(PlayerEscape.decide(isFullScreen: true), .exitFullScreen)
        XCTAssertEqual(PlayerEscape.decide(isFullScreen: false), .closeWindow)

        let page = try source("Player/PlayerPage.swift")
        XCTAssertTrue(page.contains(".onExitCommand(perform: leaveOnEscape)"))
        let leave = try XCTUnwrap(page.range(of: "private func leaveOnEscape()").map { String(page[$0.upperBound...].prefix(400)) })
        XCTAssertTrue(leave.contains("case .closeWindow: playerWindow.close()"), "Closes the window, as ⌘W does")
        XCTAssertTrue(leave.contains("playerWindow.requestFullScreenToggle(in: window)"),
                      "Escape must use the same guarded native transition as the double click")
        XCTAssertFalse(page.contains("browse.goBack()"), "The main window stays on its page")
        let model = try source("Player/PlayerWindowModel.swift")
        let start = try XCTUnwrap(model.range(of: "func requestFullScreenToggle(in source: NSWindow) {"))
        let toggle = String(model[start.upperBound...]).components(separatedBy: "\n    }")[0]
        XCTAssertTrue(toggle.contains("source === window"), "Only the bound player window may transition")
        XCTAssertTrue(toggle.contains("!isChangingFullScreen"), "A second Escape cannot start an overlapping transition")
        XCTAssertTrue(toggle.contains("source.toggleFullScreen(nil)"), "The approved path must toggle the native window")
        XCTAssertTrue(model.contains("window.performClose(nil)"), "Closing goes the way of the close button")
    }

    // MARK: The player window

    func testThePlayerIsAWindowOfItsOwnWithoutTitleBarOrToolbar() throws {
        let app = try source("App.swift")
        XCTAssertTrue(app.contains("Window(localizer.t(L.Playback.windowTitle), id: PlayerWindowScene.id)"),
                      "One window scene: there is never a second player")
        XCTAssertTrue(app.contains(".windowStyle(.titleBar)"), "Keep native top-edge traffic lights")
        let playerWindow = try source("Player/PlayerWindow.swift")
        XCTAssertTrue(playerWindow.contains("window.titlebarAppearsTransparent = true"))
        XCTAssertTrue(playerWindow.contains(".windowToolbarFullScreenVisibility(.onHover)"))
        XCTAssertFalse(playerWindow.contains(".animator().alphaValue = 0"), "Do not disable the green exit")
        let page = try source("Player/PlayerPage.swift")
        XCTAssertFalse(page.contains(".toolbar {"), "No toolbar: AVKit's bar and the window's own glass")
        XCTAssertTrue(page.contains(".ignoresSafeArea()"), "The picture runs under the window's buttons")

        // The main window no longer pushes a player or folds its sidebar for one.
        let shell = try source("Shell/BrowseShell.swift")
        XCTAssertFalse(shell.contains("PlayerPage("))
        XCTAssertFalse(shell.contains("columnVisibility"))
        XCTAssertFalse(shell.contains(".windowToolbarFullScreenVisibility("))
        XCTAssertTrue(shell.contains("player.registerSceneOpener { openWindow(id: PlayerWindowScene.id) }"))

        // AVKit's own buttons that would not work right here stay off.
        let player = try source("Player/NativeVideoPlayer.swift")
        XCTAssertTrue(player.contains("playerView.controlsStyle = .floating"))
        XCTAssertTrue(player.contains("playerView.allowsPictureInPicturePlayback = false"),
                      "Picture in Picture would show the video without its subtitles")
        XCTAssertTrue(player.contains("playerView.showsSharingServiceButton = false"),
                      "It would share the clean original, not the library's result")
        XCTAssertTrue(player.contains("playerView.showsFullScreenToggleButton = false"),
                      "The window goes full screen, with its own controls")
    }

    func testPictureSurfaceSurvivesMissingAndReplacedNativeOverlay() throws {
        let ownership = PlayerPictureSurfaceOwner()
        var initial: NSView? = NSView(frame: .zero)
        weak var retained = initial
        let doubleClick = NSClickGestureRecognizer()
        doubleClick.numberOfClicksRequired = 2
        try XCTUnwrap(initial).addGestureRecognizer(doubleClick)

        ownership.install(try XCTUnwrap(initial), in: nil)
        initial = nil
        let surface = try XCTUnwrap(retained, "The outer player, not AVKit's optional overlay, owns the surface")
        XCTAssertNil(surface.superview)

        let firstOverlay = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        ownership.reconcile(in: firstOverlay)
        ownership.reconcile(in: firstOverlay)
        XCTAssertTrue(surface.superview === firstOverlay)
        XCTAssertEqual(firstOverlay.subviews.count, 1)
        XCTAssertEqual(surface.frame, firstOverlay.bounds)

        let replacement = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        ownership.reconcile(in: nil)
        ownership.reconcile(in: replacement)
        XCTAssertTrue(firstOverlay.subviews.isEmpty)
        XCTAssertTrue(surface.superview === replacement)
        XCTAssertEqual(surface.frame, replacement.bounds)
        XCTAssertEqual(surface.gestureRecognizers.count, 1)
        XCTAssertTrue(surface.gestureRecognizers.first === doubleClick)

        ownership.remove()
        ownership.reconcile(in: replacement)
        XCTAssertNil(surface.superview)
        XCTAssertTrue(replacement.subviews.isEmpty)
    }


    func testNativeControlsRejectUnprovedPictureHits() {
        let player = NSView(frame: .zero)
        let overlay = NSView(frame: .zero)
        let picture = NSView(frame: .zero)
        let slider = NSSlider(frame: .zero)
        let unknown = NSView(frame: .zero)
        player.addSubview(overlay)
        overlay.addSubview(picture)
        player.addSubview(slider)
        player.addSubview(unknown)
        XCTAssertTrue(PlayerVideoView.isPlainPictureHit(picture, player: player, surface: picture, overlay: overlay))
        XCTAssertFalse(PlayerVideoView.isPlainPictureHit(slider, player: player, surface: picture, overlay: overlay))
        XCTAssertFalse(PlayerVideoView.isPlainPictureHit(unknown, player: player, surface: picture, overlay: overlay, insideVideo: true))
        XCTAssertFalse(PlayerVideoView.isPlainPictureHit(nil, player: player, surface: picture, overlay: overlay))
    }

    func testNativeTabRevealCannotBypassPressedPointerOrFullscreenOwner() {
        let gate = NativeWindowTransportOwnership.self
        // Tab/Shift-Tab may wake promptly once a press ended, without waiting
        // out the pointer's re-click interval.
        XCTAssertTrue(gate.permitsStyleChange(pressedMouse: false, waitingForClick: true,
                                             keyboardWake: true, windowTransition: false))
        XCTAssertFalse(gate.permitsStyleChange(pressedMouse: false, waitingForClick: true,
                                              keyboardWake: false, windowTransition: false))
        for transition in [nil, Optional(true), Optional(false)] {
            XCTAssertFalse(gate.permitsStyleChange(pressedMouse: true, waitingForClick: false,
                                                  keyboardWake: true, windowTransition: transition))
        }
        XCTAssertFalse(gate.permitsStyleChange(pressedMouse: false, waitingForClick: false,
                                              keyboardWake: true, windowTransition: true))
        XCTAssertFalse(gate.permitsStyleChange(pressedMouse: false, waitingForClick: false,
                                              keyboardWake: true, windowTransition: nil))
        XCTAssertTrue(gate.permitsOwnerReveal(ownsVisibleWindow: true, ownsCurrentPlayer: true, menuOpen: false))
        XCTAssertFalse(gate.permitsOwnerReveal(ownsVisibleWindow: false, ownsCurrentPlayer: true, menuOpen: false))
        XCTAssertFalse(gate.permitsOwnerReveal(ownsVisibleWindow: true, ownsCurrentPlayer: false, menuOpen: false))
        XCTAssertFalse(gate.permitsOwnerReveal(ownsVisibleWindow: true, ownsCurrentPlayer: true, menuOpen: true))
    }

    func testNativeChromePreservesMenuScrubKeyboardAndVoiceOverOwnership() {
        let chrome = PlayerChrome()
        let t = Date(timeIntervalSinceReferenceDate: 10)
        let p = CGPoint(x: 50, y: 50)
        chrome.samplePointer(at: p, isPlaying: true, now: t)
        chrome.samplePointer(at: p, isPlaying: true, now: t.addingTimeInterval(6))
        XCTAssertFalse(chrome.controlsShown(isPlaying: true))

        let menu = NSMenu()
        let submenu = NSMenu()
        let unrelated = NSMenu()
        chrome.menuTrackingChanged(menu, tracking: true, now: t.addingTimeInterval(6))
        chrome.menuTrackingChanged(submenu, tracking: true, now: t.addingTimeInterval(6))
        chrome.menuTrackingChanged(unrelated, tracking: false, now: t.addingTimeInterval(7))
        chrome.menuTrackingChanged(submenu, tracking: false, now: t.addingTimeInterval(7))
        XCTAssertTrue(chrome.menuIsOpen)
        chrome.menuTrackingChanged(menu, tracking: false, now: t.addingTimeInterval(8))
        XCTAssertFalse(chrome.menuIsOpen)
        XCTAssertTrue(chrome.controlsShown(isPlaying: true))

        chrome.noteTransport(hovered: false, held: true, now: t.addingTimeInterval(10))
        chrome.samplePointer(at: p, isPlaying: true, now: t.addingTimeInterval(14))
        XCTAssertTrue(chrome.controlsShown(isPlaying: true))
        chrome.noteTransport(hovered: false, held: false, now: t.addingTimeInterval(15))
        chrome.samplePointer(at: p, isPlaying: true, now: t.addingTimeInterval(19))
        XCTAssertFalse(chrome.controlsShown(isPlaying: true))

        chrome.toggleControls(at: p, isPlaying: true, now: t.addingTimeInterval(19), wasShown: true)
        XCTAssertTrue(chrome.pictureControlsHidden)
        chrome.wakeFromKeyboard(at: t.addingTimeInterval(20))
        XCTAssertTrue(chrome.keyboardControls)
        XCTAssertFalse(chrome.pictureControlsHidden)
        chrome.noteVoiceOver(true)
        chrome.toggleControls(at: p, isPlaying: true, now: t.addingTimeInterval(21), wasShown: true)
        XCTAssertFalse(chrome.pictureControlsHidden)
        XCTAssertTrue(chrome.controlsShown(isPlaying: true))
    }

    func testNativeGreenRemainsEligibleForFirstClickWithoutOpeningAWindow() throws {
        let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 640, height: 360),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        let green = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let oldAction = green.action
        let point = green.convert(NSPoint(x: green.bounds.midX, y: green.bounds.midY), to: nil)
        green.alphaValue = 0
        XCTAssertFalse(PlayerWindowButtons.prepareClick(at: point, in: window),
                       "Pass the same click through to AppKit after revealing green")
        XCTAssertEqual(green.alphaValue, 1)
        XCTAssertEqual(green.action, oldAction)
    }


    func testFirstPictureClickWhileVisibleStaysHiddenAfterPointerReentry() {
        let p = CGPoint(x: 120, y: 90)
        let t = Date(timeIntervalSinceReferenceDate: 10)
        let chrome = PlayerChrome()
        chrome.toggleControls(at: p, isPlaying: true, now: t, wasShown: true)
        XCTAssertTrue(chrome.pictureControlsHidden)
        chrome.samplePointer(at: p, isPlaying: true, now: t.addingTimeInterval(5))
        XCTAssertTrue(chrome.pictureControlsHidden)
        chrome.samplePointer(at: .init(x: 130, y: 90), isPlaying: true, now: t.addingTimeInterval(6))
        XCTAssertFalse(chrome.pictureControlsHidden)
    }

    func testOnlyPairedPictureDownsInTheSameWindowToggle() {
        var router = PlayerPictureDoubleClick()
        func down(_ count: Int, _ picture: Bool = true, _ window: Int = 1, key: Bool = true) -> Bool {
            router.down(count: count, eligible: picture, windowNumber: window, windowIsKey: key)
        }
        XCTAssertFalse(down(1, key: false)); XCTAssertTrue(down(2, key: true)) // first mouse activates
        XCTAssertTrue(router.suppressSingle)
        XCTAssertTrue(router.up(count: 2, windowNumber: 1))
        XCTAssertFalse(router.up(count: 2, windowNumber: 1)) // no double consumption
        XCTAssertFalse(down(1)); XCTAssertFalse(router.suppressSingle) // no timeout on the next click
        XCTAssertFalse(down(2, key: false)) // never toggle a departed window
        XCTAssertFalse(down(1)); XCTAssertTrue(down(2)) // enter
        XCTAssertFalse(router.up(count: 2, windowNumber: 2)) // transition moved the up elsewhere
        XCTAssertFalse(router.up(count: 2, windowNumber: 1)) // no stale capture
        XCTAssertFalse(down(1)); XCTAssertTrue(down(2)) // exit
        XCTAssertFalse(router.up(count: 1, windowNumber: 1)) // wrong release
        XCTAssertFalse(down(2)); XCTAssertFalse(down(3))
        XCTAssertFalse(down(1, false)); XCTAssertFalse(down(2)) // inspector -> picture
        XCTAssertFalse(down(1)); XCTAssertFalse(down(2, false)) // picture -> transport
        XCTAssertFalse(down(1)); XCTAssertFalse(down(2, true, 2)) // other window
    }

    func testPictureClickAndPointerShareOneVisibilityState() {
        let origin = CGPoint(x: 100, y: 80)
        let start = Date(timeIntervalSinceReferenceDate: 1)
        for playing in [false, true] {
            let chrome = PlayerChrome()
            chrome.samplePointer(at: origin, isPlaying: playing, now: start)
            XCTAssertTrue(chrome.controlsShown(isPlaying: playing))
            chrome.toggleControls(at: origin, isPlaying: playing, now: start)
            chrome.samplePointer(at: CGPoint(x: 104, y: 80), isPlaying: playing, now: start.addingTimeInterval(1))
            XCTAssertTrue(chrome.pictureControlsHidden)
            XCTAssertFalse(chrome.controlsShown(isPlaying: playing))
            chrome.toggleControls(at: origin, isPlaying: playing, now: start.addingTimeInterval(2))
            XCTAssertTrue(chrome.controlsShown(isPlaying: playing))
            chrome.samplePointer(at: origin, isPlaying: playing, now: start.addingTimeInterval(6))
            XCTAssertEqual(chrome.controlsShown(isPlaying: playing), !playing)

            chrome.samplePointer(at: nil, isPlaying: playing, now: start.addingTimeInterval(7))
            XCTAssertFalse(chrome.controlsShown(isPlaying: playing))
            chrome.samplePointer(at: origin, isPlaying: playing, now: start.addingTimeInterval(8))
            XCTAssertTrue(chrome.controlsShown(isPlaying: playing))
            chrome.toggleControls(at: origin, isPlaying: playing, now: start.addingTimeInterval(8))
            chrome.samplePointer(at: CGPoint(x: 105, y: 80), isPlaying: playing, now: start.addingTimeInterval(9))
            XCTAssertTrue(chrome.controlsShown(isPlaying: playing))
        }
    }

    func testClickWakesIdleControlsAndPausingResetsManualHide() {
        let chrome = PlayerChrome()
        let point = CGPoint(x: 30, y: 70)
        let start = Date(timeIntervalSinceReferenceDate: 1)
        chrome.samplePointer(at: point, isPlaying: true, now: start)
        chrome.samplePointer(at: point, isPlaying: true, now: start.addingTimeInterval(4))
        XCTAssertFalse(chrome.controlsShown(isPlaying: true))
        chrome.toggleControls(at: point, isPlaying: true, now: start.addingTimeInterval(5))
        XCTAssertTrue(chrome.controlsShown(isPlaying: true))
        chrome.toggleControls(at: point, isPlaying: true, now: start.addingTimeInterval(6))
        chrome.samplePointer(at: point, isPlaying: false, now: start.addingTimeInterval(7))
        XCTAssertTrue(chrome.controlsShown(isPlaying: false))
    }

    func testPlayerKeepsTheSystemGreenButtonAndSupportsFullScreenAfterReattachment() throws {
        let window = NSWindow(contentRect: CGRect(x: 80, y: 80, width: 640, height: 360),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        let button = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let originalAction = button.action
        let frame = window.frame
        for behavior: NSWindow.CollectionBehavior in [.fullScreenNone, .fullScreenAuxiliary, .fullScreenPrimary] {
            window.collectionBehavior = [behavior, .fullScreenAllowsTiling]
            PlayerWindowAccessor.AccessorView.enableFullScreen(in: window)
            XCTAssertTrue(window.collectionBehavior.contains([.fullScreenPrimary, .fullScreenAllowsTiling]))
            XCTAssertTrue(window.collectionBehavior.intersection([.fullScreenNone, .fullScreenAuxiliary]).isEmpty)
            XCTAssertEqual(button.action, originalAction)
            XCTAssertEqual(window.frame, frame)
        }
    }

    func testPictureClickUsesMouseDownVisibilityAndDoesNotReshowWhenLeaving() {
        let chrome = PlayerChrome()
        let t = Date(timeIntervalSinceReferenceDate: 1)
        let p = CGPoint(x: 30, y: 70)
        chrome.samplePointer(at: p, isPlaying: true, now: t)
        let shown = chrome.controlsShown(isPlaying: true)
        chrome.samplePointer(at: p, isPlaying: true, now: t.addingTimeInterval(3.1))
        XCTAssertFalse(chrome.controlsShown(isPlaying: true))
        chrome.toggleControls(at: p, isPlaying: true, now: t.addingTimeInterval(3.2), wasShown: shown)
        XCTAssertTrue(chrome.pictureControlsHidden)
        chrome.samplePointer(at: nil, isPlaying: true, now: t.addingTimeInterval(4))
        XCTAssertTrue(chrome.pictureControlsHidden)
        chrome.samplePointer(at: p, isPlaying: true, now: t.addingTimeInterval(5))
        XCTAssertFalse(chrome.pictureControlsHidden)
        XCTAssertTrue(chrome.controlsShown(isPlaying: true))
    }

    func testHiddenTrafficLightsWakeBeforeTheNextClickAndEscapeUsesNormalClose() throws {
        final class Observer: NSObject, NSWindowDelegate {
            var requests = 0
            func windowShouldClose(_ sender: NSWindow) -> Bool {
                requests += 1
                return false
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 360),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let delegate = Observer()
        window.delegate = delegate
        let green = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let red = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let player = PlayerWindowModel(defaults: defaults, showMainWindow: {})
        player.attach(window)
        let point = green.convert(CGPoint(x: green.bounds.midX, y: green.bounds.midY), to: nil)
        for button in PlayerWindowButtons.buttons(in: window) { button.alphaValue = 0 }
        XCTAssertFalse(PlayerWindowButtons.revealIfHidden(at: CGPoint(x: 300, y: 200), in: window))
        XCTAssertTrue(PlayerWindowButtons.revealIfHidden(at: point, in: window))
        XCTAssertEqual(green.alphaValue, 1)
        XCTAssertFalse(PlayerWindowButtons.revealIfHidden(at: point, in: window))
        red.alphaValue = 0
        player.close()
        XCTAssertEqual(red.alphaValue, 1)
        XCTAssertEqual(delegate.requests, 1)
        window.delegate = nil
    }

    func testTheWindowsOwnControlsComeAndGoWithAVKits() {
        func shown(
            picture: Bool = true, inside: Bool = true, moved: Bool = true, playing: Bool = true,
            menu: Bool = false, hovered: Bool = false
        ) -> Bool {
            PlayerOverlayVisibility.isShown(
                hasPicture: picture, pointerInside: inside, movedRecently: moved, isPlaying: playing,
                menuIsOpen: menu, isHovered: hovered
            )
        }
        XCTAssertTrue(shown(), "The pointer moves over the picture")
        XCTAssertFalse(shown(moved: false), "It rested while the video plays: gone with AVKit's bar")
        XCTAssertTrue(shown(moved: false, playing: false), "Paused: they stay")
        XCTAssertFalse(shown(inside: false, playing: false), "The pointer left the picture")
        XCTAssertTrue(shown(moved: false, menu: true), "Their menu is open")
        XCTAssertTrue(shown(moved: false, hovered: true), "The pointer is on them")
        XCTAssertTrue(shown(picture: false, inside: false), "No picture: no bar to go with, the transcript stays at hand")

        XCTAssertTrue(PlayerOverlayVisibility.hidesPointer(
            wasShown: true, isShown: false, isPlaying: true, pointerInside: true, windowIsKey: true
        ), "The pointer goes with them during playback")
        XCTAssertFalse(PlayerOverlayVisibility.hidesPointer(
            wasShown: true, isShown: false, isPlaying: true, pointerInside: true, windowIsKey: false
        ), "Not over a window that is not in front")
        XCTAssertFalse(PlayerOverlayVisibility.hidesPointer(
            wasShown: true, isShown: false, isPlaying: true, pointerInside: false, windowIsKey: true
        ))
        XCTAssertFalse(PlayerOverlayVisibility.hidesPointer(
            wasShown: false, isShown: true, isPlaying: true, pointerInside: true, windowIsKey: true
        ))


    }

    func testTheWindowsOwnControlsLeaveNoGlassBehind() throws {
        let window = try source("Player/PlayerWindow.swift")
        let controls = try XCTUnwrap(window.range(of: "struct PlayerWindowControls: View").map {
            String(window[$0.upperBound...].prefix(6000))
        })
        XCTAssertTrue(controls.contains("if isShown {\n                buttons\n                    .transition(.opacity)"),
                      "Faded, they leave the view tree, glass and all")
        XCTAssertFalse(window.contains("GlassEffectContainer"), "No container that keeps drawing faded glass")
        XCTAssertTrue(controls.contains("FeedbackLook(reduceTransparency: reduceTransparency, reduceMotion: reduceMotion"))
        XCTAssertTrue(window.contains(".glassEffect(.regular, in: .capsule)"))
        XCTAssertTrue(window.contains(".background(Color(nsColor: .windowBackgroundColor), in: .capsule)"),
                      "Reduce Transparency: a solid plate")
        XCTAssertTrue(controls.contains("NSCursor.setHiddenUntilMouseMoves(true)"))
        // The pointer is shared with the subtitle's host, which samples it.
        let page = try source("Player/PlayerPage.swift")
        XCTAssertTrue(page.contains("chrome: chrome,"))
        XCTAssertTrue(page.contains("PlayerWindowControls("))
    }

    // MARK: Subtitle and transcript buttons

    func testThePlayersOwnButtonsAreSubtitlesAndTranscriptWithoutTheSite() throws {
        let page = try source("Player/PlayerPage.swift")
        XCTAssertFalse(page.contains(".navigationSubtitle("), "No site under the title")
        XCTAssertTrue(page.contains("inProgress: subtitlesInProgress?.step"))
        XCTAssertFalse(page.contains(".pickerStyle(.segmented)"), "One subtitle menu, not four segments")
        XCTAssertTrue(page.contains("systemImage: \"captions.bubble\""))
        let window = try source("Player/PlayerWindow.swift")
        XCTAssertTrue(window.contains("SubtitleMenu(session: session, inProgress: inProgress)"))
        XCTAssertTrue(window.contains("BrowsePage.player.inspectorToggle(isShown: playerWindow.showsInspector)"),
                      "The transcript's button, named as before")
        XCTAssertTrue(window.contains("playerWindow.toggleInspector()"))
        let shell = try source("Shell/BrowseShell.swift")
        XCTAssertFalse(shell.contains("square.and.arrow.up.on.square"), "No Export in a toolbar")
    }

    func testTheSubtitleMenuIsOffOnlyWithNothingToChoose() throws {
        let (session, _, _) = try readySession()
        XCTAssertTrue(SubtitleMenu.isEnabled(session))
        let empty = PlaybackSession(defaults: defaults)
        XCTAssertFalse(SubtitleMenu.isEnabled(empty), "No picture, no subtitle: greyed out")
        let localizer = Localizer(language: .zhHans)
        XCTAssertEqual(SubtitleMenu.title(.bilingual, localizer: localizer), "双语")
    }

    // MARK: Menu bar

    func testTheControlsMenuHasTheSubtitlesAndTheViewMenuDoesNot() throws {
        let commands = try source("Shell/BrowseCommands.swift")
        XCTAssertTrue(commands.contains("CommandMenu(localizer.t(L.Playback.menu))"))
        let controls = try XCTUnwrap(commands.range(of: "struct PlaybackMenuItems").map {
            String(commands[$0.upperBound...].prefix(4000))
        })
        XCTAssertTrue(controls.contains("SubtitleModeChoices(session: session, localizer: localizer, showsShortcuts: true)"))
        XCTAssertTrue(controls.contains("SubtitleLayerToggles(session: session, localizer: localizer, showsShortcuts: true)"))
        XCTAssertFalse(controls.contains(".keyboardShortcut(.space"), "Space is the page's, not a menu shortcut")
        XCTAssertTrue(controls.contains("TextEditing.perform(#selector(NSResponder.moveWordLeft(_:)))"),
                      "⌥← still moves by word in a text field")
        XCTAssertTrue(controls.contains("TextEditing.perform(#selector(NSResponder.moveWordRight(_:)))"))
        let view = try XCTUnwrap(commands.range(of: "private struct BrowseViewMenuItems").map {
            String(commands[$0.upperBound...].prefix(5000))
        })
        XCTAssertFalse(view.contains("Subtitle"), "The subtitle switch moved to Controls")

        XCTAssertEqual(SubtitleModeChoices.shortcuts.map(\.1), ["1", "2", "3", "0"], "The shortcuts did not change")
        XCTAssertEqual(SubtitleLayerToggles.screenTextShortcut, "4")
        XCTAssertEqual(SubtitleLayerToggles.glossShortcut, "5")
    }

    func testTheControlsMenuActsOnlyOnAnOpenPlayer() {
        let session = PlaybackSession(defaults: defaults)
        XCTAssertTrue(PlaybackMenuItems.session(page: .player, focused: session) === session)
        XCTAssertNil(PlaybackMenuItems.session(page: .detail, focused: session), "A page that is going away")
        XCTAssertNil(PlaybackMenuItems.session(page: .library, focused: session))
        XCTAssertNil(PlaybackMenuItems.session(page: nil, focused: session), "No main window in front")
    }

    func testTheControlsWordsInEveryLanguage() {
        let keys = [
            L.Playback.menu, L.Playback.play, L.Playback.pause, L.Playback.skipBack, L.Playback.skipForward,
            L.Playback.previousLine, L.Playback.nextLine, L.Playback.speed,
        ]
        for language in ResolvedLanguage.allCases {
            for key in keys {
                let text = LocalizedStrings.string(key, language: language)
                XCTAssertFalse(text.isEmpty)
                XCTAssertNotEqual(text, key, "\(language) has \(key)")
            }
        }
        XCTAssertEqual(LocalizedStrings.string(L.Playback.menu, language: .zhHans), "控制")
        XCTAssertEqual(LocalizedStrings.string(L.Playback.skipBack, language: .zhHans), "后退 10 秒")
        XCTAssertEqual(LocalizedStrings.string(L.Playback.previousLine, language: .zhHant), "上一句")
        XCTAssertEqual(LocalizedStrings.string(L.Playback.menu, language: .en), "Controls")
    }

    // MARK: Now Playing

    func testAVKitLeavesNowPlayingToThePage() {
        let view = AVPlayerView()
        NativeVideoPlayer.configure(view)
        XCTAssertFalse(view.updatesNowPlayingInfoCenter, "AVKit knows neither the library's title nor the cover")
        XCTAssertEqual(view.controlsStyle, .floating)
    }

    /// 12-15: Picture in Picture showed the video without its subtitles (they
    /// are drawn over the player in the window, which the small window never
    /// shows), so it is off for every file until it can carry them
    /// (docs/exec-plans/2026-12-15-pip-subtitles.md). This replaces PLAYER-3,
    /// which offered it for files the system decodes.
    func testPictureInPictureIsOffForEveryFile() {
        let view = AVPlayerView()
        view.allowsPictureInPicturePlayback = true
        NativeVideoPlayer.configure(view)
        XCTAssertFalse(view.allowsPictureInPicturePlayback, "the small window would show no subtitles")
        let coordinator = NativeVideoPlayer.Coordinator()

        let system = PlaybackSession(defaults: defaults)
        system.setVideo(URL(fileURLWithPath: "/nonexistent-h264.mp4"), hasBurnedSubtitles: false)
        NativeVideoPlayer.configureSoftwarePicture(view, coordinator: coordinator, session: system)
        XCTAssertFalse(view.allowsPictureInPicturePlayback, "a file the system decodes")

        let software = PlaybackSession(defaults: defaults)
        software.softwarePlaybackCheck = { _, _ in nil }
        software.setVideo(URL(fileURLWithPath: "/nonexistent-av1.mp4"), hasBurnedSubtitles: false, decodesInSoftware: true)
        NativeVideoPlayer.configureSoftwarePicture(view, coordinator: coordinator, session: software)
        XCTAssertFalse(view.allowsPictureInPicturePlayback, "a picture the app draws")

        NativeVideoPlayer.configureSoftwarePicture(view, coordinator: coordinator, session: system)
        XCTAssertFalse(view.allowsPictureInPicturePlayback, "not given back when the next file is one the system decodes")
    }

    func testNowPlayingSaysTheTitleLengthPlaceAndSpeed() {
        let info = NowPlayingInfo.make(title: "Talk", duration: 600, elapsed: 90, rate: 1.5, defaultRate: 1.5, artwork: nil)
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Talk")
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? Double, 600)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 90)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1.5)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyMediaType] as? UInt, MPNowPlayingInfoMediaType.video.rawValue)
        XCTAssertNil(info[MPMediaItemPropertyArtwork])

        let unknown = NowPlayingInfo.make(title: "", duration: .nan, elapsed: .nan, rate: 0, defaultRate: 0, artwork: nil)
        XCTAssertNil(unknown[MPMediaItemPropertyPlaybackDuration], "An unknown length is left out")
        XCTAssertEqual(unknown[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 0)
        XCTAssertEqual(unknown[MPNowPlayingInfoPropertyDefaultPlaybackRate] as? Double, 1)
    }

    func testTheMediaKeysActOnTheSession() throws {
        let (session, clock, player) = try readySession()
        clock.time = 7
        NowPlayingCommand.nextLine.perform(on: session)
        XCTAssertEqual(session.currentCueIndex, 2, "The next track key goes to the next line")
        clock.time = 1
        NowPlayingCommand.skipForward.perform(on: session)
        XCTAssertEqual(session.currentCueIndex, 2)
        NowPlayingCommand.play.perform(on: session)
        XCTAssertNotEqual(player.rate, 0)
        NowPlayingCommand.pause.perform(on: session)
        XCTAssertEqual(player.rate, 0)

        let page = try source("Player/PlayerPage.swift")
        XCTAssertTrue(page.contains("nowPlaying.stop()"), "Nothing of a closed page stays in Control Center")
    }

    func testTheOldPageGoingDoesNotClearTheNewVideosNowPlaying() throws {
        let (first, _, _) = try readySession()
        let (second, _, _) = try readySession()
        let old = NowPlayingController(), new = NowPlayingController()
        old.follow(first, title: "Old")
        // Straight from one video to the next: the new page comes in first.
        new.follow(second, title: "New")
        old.stop()
        XCTAssertTrue(new.ownsNowPlaying)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "New")
        XCTAssertTrue(MPRemoteCommandCenter.shared().togglePlayPauseCommand.isEnabled)
        new.stop()
        XCTAssertNil(NowPlayingController.owner)
        XCTAssertFalse(MPRemoteCommandCenter.shared().togglePlayPauseCommand.isEnabled, "The keys go back to other apps")
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
    }
}
