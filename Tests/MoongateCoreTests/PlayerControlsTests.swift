import AppKit
import AVFoundation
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
        XCTAssertEqual(PlayerKeys.responder(NSTableView()), .list, "The transcript's list")
        XCTAssertEqual(PlayerKeys.responder(PlayerSurfaceView(frame: .zero)), .other)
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
        let input = try source("Player/NativeVideoPlayer.swift")
        XCTAssertTrue(input.contains("NSEvent.addLocalMonitorForEvents"))
        XCTAssertTrue(input.contains("case .close:"))
        XCTAssertTrue(input.contains("case .fullScreen:"))
        XCTAssertTrue(page.contains("onClose: { [playerWindow] in playerWindow.close() }"))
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
        let probe = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        PlayerWindowAccessor.AccessorView.configureTitleBar(in: probe)
        XCTAssertTrue(probe.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(probe.titlebarAppearsTransparent)
        XCTAssertEqual(probe.titleVisibility, .hidden)
        XCTAssertEqual(probe.titlebarSeparatorStyle, .none)
        XCTAssertEqual(probe.contentView?.frame.height, probe.frame.height)
        PlayerWindowButtons.setVisible(false, in: probe)
        XCTAssertTrue(PlayerWindowButtons.buttons(in: probe).allSatisfy { $0.alphaValue == 0 })
        PlayerWindowButtons.setVisible(true, in: probe)
        XCTAssertTrue(PlayerWindowButtons.buttons(in: probe).allSatisfy { !$0.isHidden && $0.alphaValue == 1 })
        XCTAssertTrue(playerWindow.contains(".windowToolbarFullScreenVisibility(.onHover)"))
        XCTAssertFalse(playerWindow.contains(".animator().alphaValue = 0"), "Do not disable the green exit")
        let page = try source("Player/PlayerPage.swift")
        XCTAssertFalse(page.contains(".toolbar {"), "The player has no extra toolbar")
        XCTAssertTrue(page.contains(".ignoresSafeArea(edges: .vertical)"), "Under the window's buttons, but never under the inspector")

        // The main window no longer pushes a player or folds its sidebar for one.
        let shell = try source("Shell/BrowseShell.swift")
        XCTAssertFalse(shell.contains("PlayerPage("))
        XCTAssertFalse(shell.contains("columnVisibility"))
        XCTAssertFalse(shell.contains(".windowToolbarFullScreenVisibility("))
        XCTAssertTrue(shell.contains("player.registerSceneOpener { openWindow(id: PlayerWindowScene.id) }"))

        let player = try source("Player/NativeVideoPlayer.swift")
        XCTAssertTrue(player.contains("AVPlayerLayer"))
        XCTAssertFalse(player.contains("AVPlayerView"))
        XCTAssertFalse(player.contains("NSSharingService"))
        XCTAssertTrue(page.contains("playerWindow.requestFullScreenToggle(in: window)"))
    }

    func testSurfaceOwnsOnePictureAndSubtitleAcrossPlayerChanges() throws {
        let surface = PlayerSurfaceView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        let session = PlaybackSession(defaults: defaults)
        let controls = PlayerControlsModel()
        surface.install(session: session, appearance: .init(), controls: controls)
        surface.player = AVPlayer()
        let picture = surface.picture
        let overlay = try XCTUnwrap(surface.subviews.last as? PassthroughHostingView<SubtitleOverlayView>)
        XCTAssertTrue(surface.subviews.first === picture)
        XCTAssertEqual(surface.subviews.count, 2)
        XCTAssertEqual(surface.videoLayer.videoGravity, .resizeAspect)
        XCTAssertTrue(surface.acceptsFirstMouse(for: nil))
        surface.player = AVPlayer()
        surface.setFrameSize(CGSize(width: 800, height: 450))
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(surface.videoLayer.frame, surface.bounds)
        XCTAssertEqual(picture.frame, surface.bounds)
        XCTAssertEqual(overlay.frame, surface.bounds)
        XCTAssertTrue(surface.subviews.last === overlay)
        XCTAssertEqual(surface.subviews.count, 2)
    }

    func testOnlyPictureReceivesUncoveredHits() {
        let parent = NSView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        let surface = PlayerSurfaceView(frame: parent.bounds)
        parent.addSubview(surface)
        surface.install(session: PlaybackSession(defaults: defaults), appearance: .init(), controls: PlayerControlsModel())
        let point = CGPoint(x: 50, y: 50)
        XCTAssertTrue(parent.hitTest(point) === surface)
        for child in [NSButton(), NSSlider(), NSView()] {
            child.frame = CGRect(x: 30, y: 30, width: 60, height: 60)
            parent.addSubview(child)
            XCTAssertFalse(parent.hitTest(point) === surface)
            child.removeFromSuperview()
        }
        XCTAssertNil(parent.hitTest(CGPoint(x: -1, y: -1)))
    }

    func testTabWakesWithoutStealingFocusOrReleasingHolds() {
        let model = PlayerControlsModel()
        model.playback(hasPicture: true, playing: true, now: 1)
        model.hold(.drag, true, now: 2)
        model.wake(now: 3)
        XCTAssertNil(model.deadline)
        model.hold(.drag, false, now: 4)
        XCTAssertEqual(model.deadline, 6.5)
        model.expire(now: 7)
        XCTAssertFalse(model.isVisible)
        model.wake(now: 8)
        XCTAssertTrue(model.isVisible)
        XCTAssertEqual(model.deadline, 10.5)
    }

    func testMenuScrubKeyboardAndVoiceOverOwnership() {
        let model = PlayerControlsModel()
        let menu = NSMenu(), submenu = NSMenu(), unrelated = NSMenu()
        model.playback(hasPicture: true, playing: true, now: 1)
        model.expire(now: 6)
        XCTAssertFalse(model.isVisible)
        model.menu(ObjectIdentifier(menu), tracking: true, now: 6)
        model.menu(ObjectIdentifier(submenu), tracking: true, now: 6)
        model.menu(ObjectIdentifier(unrelated), tracking: false, now: 7)
        model.menu(ObjectIdentifier(submenu), tracking: false, now: 7)
        XCTAssertTrue(model.menuOpen)
        model.menu(ObjectIdentifier(menu), tracking: false, now: 8)
        XCTAssertFalse(model.menuOpen)
        XCTAssertTrue(model.isVisible)
        model.hold(.drag, true, now: 10)
        model.expire(now: 14)
        XCTAssertTrue(model.isVisible)
        model.hold(.drag, false, now: 15)
        model.expire(now: 19)
        XCTAssertFalse(model.isVisible)
        model.click(at: .zero, wasVisible: true, now: 19)
        XCTAssertTrue(model.manuallyHidden)
        model.wake(now: 20)
        XCTAssertTrue(model.isVisible)
        XCTAssertFalse(model.manuallyHidden)
        model.voiceOver(true, now: 21)
        model.click(at: .zero, wasVisible: true, now: 22)
        XCTAssertFalse(model.manuallyHidden)
        XCTAssertTrue(model.isVisible)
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
        let model = PlayerControlsModel()
        model.playback(hasPicture: true, playing: true, now: 0)
        model.click(at: p, wasVisible: true, now: 1)
        XCTAssertTrue(model.manuallyHidden)
        model.moved(to: p, now: 5)
        XCTAssertTrue(model.manuallyHidden)
        model.moved(to: .init(x: 130, y: 90), now: 6)
        XCTAssertFalse(model.manuallyHidden)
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
        for playing in [false, true] {
            let model = PlayerControlsModel()
            model.playback(hasPicture: true, playing: playing, now: 0)
            model.moved(to: origin, now: 1)
            XCTAssertTrue(model.isVisible)
            model.click(at: origin, wasVisible: true, now: 1)
            model.moved(to: CGPoint(x: 104, y: 80), now: 2)
            XCTAssertTrue(model.manuallyHidden)
            XCTAssertFalse(model.isVisible)
            model.click(at: origin, wasVisible: false, now: 3)
            XCTAssertTrue(model.isVisible)
            model.expire(now: 6)
            XCTAssertEqual(model.isVisible, !playing)
            model.exited(now: 7)
            model.expire(now: 7.5)
            XCTAssertEqual(model.isVisible, !playing)
            model.moved(to: origin, now: 8)
            XCTAssertTrue(model.isVisible)
            model.click(at: origin, wasVisible: true, now: 8)
            model.moved(to: CGPoint(x: 105, y: 80), now: 9)
            XCTAssertTrue(model.isVisible)
        }
    }

    func testClickWakesIdleControlsAndPausingResetsManualHide() {
        let model = PlayerControlsModel()
        model.playback(hasPicture: true, playing: true, now: 0)
        model.expire(now: 4)
        XCTAssertFalse(model.isVisible)
        model.click(at: .zero, wasVisible: false, now: 5)
        XCTAssertTrue(model.isVisible)
        model.click(at: .zero, wasVisible: true, now: 6)
        model.playback(hasPicture: true, playing: false, now: 7)
        XCTAssertTrue(model.isVisible)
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
        let model = PlayerControlsModel()
        model.playback(hasPicture: true, playing: true, now: 0)
        let shown = model.isVisible
        model.expire(now: 3.1)
        XCTAssertFalse(model.isVisible)
        model.click(at: .zero, wasVisible: shown, now: 3.2)
        XCTAssertTrue(model.manuallyHidden)
        model.exited(now: 4)
        XCTAssertTrue(model.manuallyHidden)
        model.moved(to: .zero, now: 5)
        XCTAssertFalse(model.manuallyHidden)
        XCTAssertTrue(model.isVisible)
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

    func testPointerHidesOnlyOverTheKeyPicture() {
        let model = PlayerControlsModel()
        model.playback(hasPicture: true, playing: true, now: 0)
        model.moved(to: .zero, now: 1)
        XCTAssertFalse(model.hidesPointer(windowIsKey: true))
        model.expire(now: 4)
        XCTAssertTrue(model.hidesPointer(windowIsKey: true))
        XCTAssertFalse(model.hidesPointer(windowIsKey: false))
        model.exited(now: 5)
        XCTAssertFalse(model.hidesPointer(windowIsKey: true))
    }

    func testTheWindowsOwnControlsLeaveNoGlassBehind() throws {
        let page = try source("Player/PlayerPage.swift")
        XCTAssertTrue(page.contains("if controls.isVisible {"))
        XCTAssertTrue(page.contains("PlayerTransportBar("))
        XCTAssertTrue(page.contains(".transition(.opacity)"))
        XCTAssertTrue(page.contains(".allowsHitTesting(controls.isVisible)"))
        XCTAssertTrue(page.contains(".accessibilityHidden(!controls.isVisible)"))
        let transport = try XCTUnwrap(page.range(of: "private var transport: some View").map {
            page[$0.upperBound...].components(separatedBy: "private var transportActions:")[0]
        })
        XCTAssertTrue(transport.contains("PlayerTransportBar("))
        XCTAssertFalse(transport.contains("GlassEffectContainer"))
        XCTAssertFalse(try source("Player/PlayerWindow.swift").contains("GlassEffectContainer"))
        XCTAssertTrue(page.contains("controls: controls,"))
        let window = try source("Player/PlayerWindow.swift")
        XCTAssertTrue(window.contains("FeedbackLook(reduceTransparency: reduceTransparency, reduceMotion: reduceMotion"))
        XCTAssertTrue(window.contains(".glassEffect(.regular, in: .capsule)"))
        XCTAssertTrue(window.contains(".background(Color(nsColor: .windowBackgroundColor), in: .capsule)"))
        let native = try source("Player/NativeVideoPlayer.swift")
        XCTAssertTrue(native.contains("NSCursor.hide()"))
        XCTAssertTrue(native.contains("NSCursor.unhide()"))
    }

    // MARK: Subtitle and transcript buttons

    func testThePlayersOwnButtonsAreSubtitlesAndTranscriptWithoutTheSite() throws {
        let page = try source("Player/PlayerPage.swift")
        XCTAssertFalse(page.contains(".navigationSubtitle("), "No site under the title")
        XCTAssertTrue(page.contains("inProgress: subtitlesInProgress?.step"))
        XCTAssertFalse(page.contains(".pickerStyle(.segmented)"), "One subtitle menu, not four segments")
        XCTAssertTrue(page.contains("systemImage: \"captions.bubble\""))
        let window = try source("Player/PlayerWindow.swift")
        XCTAssertTrue(page.contains("SubtitleMenu(session: session, inProgress: subtitlesInProgress?.step)"))
        XCTAssertTrue(page.contains("toggleTranscript: { playerWindow.toggleInspector() }"))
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

    func testPictureLayerLeavesNowPlayingToThePage() throws {
        let native = try source("Player/NativeVideoPlayer.swift")
        XCTAssertFalse(native.contains("import AVKit"))
        XCTAssertFalse(native.contains("MPNowPlayingInfoCenter"))
        XCTAssertTrue(try source("Player/PlayerPage.swift").contains("nowPlaying.follow(session, title:"))
    }

    func testPictureInPictureIsOffForEveryFile() throws {
        let surface = PlayerSurfaceView(frame: .zero)
        let session = PlaybackSession(defaults: defaults)
        session.softwarePlaybackCheck = { _, _ in nil }
        surface.install(session: session, appearance: .init(), controls: PlayerControlsModel())
        for software in [false, true, false] {
            session.setVideo(URL(fileURLWithPath: "/nonexistent.mp4"), hasBurnedSubtitles: false, decodesInSoftware: software)
            surface.player = session.player
            surface.updatePicture(session)
            XCTAssertEqual(surface.picture.isHidden, !software)
            XCTAssertFalse(surface.responds(to: NSSelectorFromString("setAllowsPictureInPicturePlayback:")))
        }
        for file in ["NativeVideoPlayer", "PlayerPage", "PlayerTransportBar"] {
            XCTAssertFalse(try source("Player/" + file + ".swift").contains("AVPictureInPictureController"))
        }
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
