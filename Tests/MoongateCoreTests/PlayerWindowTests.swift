import AppKit
import Foundation
import MoongateCore
import MoongateMobileCore
import SwiftUI
import XCTest
@testable import Moongate

/// The player window (12-16): one at a time, opened by every Play, where it
/// was left, at the video's shape the very first time.
@MainActor
final class PlayerWindowTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    private let a = UUID()
    private let b = UUID()
    private let c = UUID()

    override func setUp() async throws {
        suite = "PlayerWindowTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private final class Opener {
        var opens = 0
        var mainWindowShown = 0
    }

    private func makePlayer(_ opener: Opener) -> PlayerWindowModel {
        let player = PlayerWindowModel(defaults: defaults, showMainWindow: { opener.mainWindowShown += 1 })
        player.registerSceneOpener { opener.opens += 1 }
        player.activateApp = {}
        // A saved frame: the window opens at once, without reading the video's size.
        PlayerWindowFrame.save(CGRect(x: 100, y: 100, width: 960, height: 540), in: defaults)
        return player
    }

    func testCornerTranscriptOnlyAppearsWithoutAPicture() throws {
        let session = PlaybackSession(defaults: defaults)
        let player = makePlayer(Opener())
        func controls(_ hasPicture: Bool) -> some View {
            PlayerCornerControls(session: session, playerWindow: player, hasPicture: hasPicture, web: false, inProgress: nil)
                .environmentObject(Localizer(language: .auto))
        }
        let visible = NSHostingView(rootView: controls(false)).fittingSize
        let hidden = NSHostingView(rootView: controls(true)).fittingSize
        let web = PlayerCornerControls(session: session, playerWindow: player, hasPicture: false, web: true, inProgress: nil)
            .environmentObject(Localizer(language: .auto))
        XCTAssertGreaterThanOrEqual(NSHostingView(rootView: web).fittingSize.width, 2 * PlayerCornerControls.height)
        XCTAssertGreaterThanOrEqual(visible.width, PlayerCornerControls.height)
        XCTAssertEqual(hidden.width, 0)
        guard let directory = ProcessInfo.processInfo.environment["MOONGATE_PLAYER_SNAPSHOTS"] else { return }
        for hasPicture in [false, true] {
            let view = controls(hasPicture)
                .padding(20)
                .frame(width: 380, height: 110, alignment: .topTrailing)
                .background(Color(white: 0.15))
                .preferredColorScheme(.dark)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 380, height: 110)
            let window = NSWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let name = hasPicture ? "corner-hidden-small.png" : "corner-shown-small.png"
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name), options: .withoutOverwriting)
            window.contentView = nil
        }
    }

    // MARK: One window at a time

    func testShowingAVideoOpensReplacesOrKeepsTheOneWindow() {
        XCTAssertEqual(PlayerWindowModel.transition(isOpen: false, showing: nil, next: a), .opens)
        XCTAssertEqual(PlayerWindowModel.transition(isOpen: false, showing: a, next: a), .opens, "Closed: it opens again")
        XCTAssertEqual(PlayerWindowModel.transition(isOpen: true, showing: a, next: b), .replaces)
        XCTAssertEqual(PlayerWindowModel.transition(isOpen: true, showing: a, next: a), .keeps)
        XCTAssertEqual(PlayerWindowModel.transition(isOpen: true, showing: nil, next: a), .opens)
    }

    func testPlayingAnotherVideoReplacesWhatTheWindowShows() {
        let opener = Opener()
        let player = makePlayer(opener)
        XCTAssertFalse(player.isOpen)
        XCTAssertEqual(player.show(a, upNext: [a, b], videoURL: nil), .opens)
        XCTAssertEqual(opener.opens, 1)
        player.windowDidAppear()
        let first = player.pageID

        XCTAssertEqual(player.show(b, upNext: [b, c], videoURL: nil), .replaces)
        XCTAssertEqual(player.itemID, b, "The new video takes the place of the old one")
        XCTAssertEqual(player.upNextOrder, [b, c], "With the row it was played from")
        XCTAssertNotEqual(player.pageID, first, "A fresh page, so the old session stops and saves its place")

        let second = player.pageID
        XCTAssertEqual(player.show(b, upNext: [b, c], videoURL: nil), .keeps)
        XCTAssertEqual(player.pageID, second, "The same video keeps its page: the play request restarts it")
        XCTAssertEqual(opener.opens, 3, "Every Play brings the one window forward; the scene never makes a second")
    }

    func testClosingTheWindowForgetsItsVideoAndTheNextPlayOpensItAgain() {
        let opener = Opener()
        let player = makePlayer(opener)
        player.show(a, upNext: [a], videoURL: nil)
        player.windowDidAppear()
        let page = player.pageID
        player.windowDidClose()
        XCTAssertFalse(player.isOpen)
        XCTAssertNil(player.itemID)
        XCTAssertNotEqual(player.pageID, page, "SwiftUI keeps a closed window's state; the page never comes back")
        XCTAssertNil(player.upNextItemID(playsHere: { _ in true }))
        XCTAssertEqual(player.show(a, upNext: [a], videoURL: nil), .opens)
    }

    func testTheVeryFirstWindowWaitsForTheVideosShape() async throws {
        let opener = Opener()
        let player = PlayerWindowModel(defaults: defaults, showMainWindow: {})
        player.registerSceneOpener { opener.opens += 1 }
        player.activateApp = {}
        let portrait = URL(fileURLWithPath: "/portrait.mp4"), wide = URL(fileURLWithPath: "/wide.mp4")
        player.loadVideoSize = { url in
            try? await Task.sleep(for: .milliseconds(20))
            return url == portrait ? CGSize(width: 1080, height: 1920) : CGSize(width: 1920, height: 1080)
        }
        player.show(a, upNext: [a], videoURL: wide)
        player.show(b, upNext: [b], videoURL: portrait)
        XCTAssertEqual(opener.opens, 0, "Not before the size is read")
        for _ in 0 ..< 100 where opener.opens == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(opener.opens, 1, "The replaced video's late size opens nothing")
        XCTAssertEqual(player.openingVideoSize, CGSize(width: 1080, height: 1920))
        let visible = CGRect(x: 0, y: 39, width: 2056, height: 1290)
        XCTAssertEqual(
            player.placement(in: visible),
            PlayerWindowFrame.initial(videoSize: CGSize(width: 1080, height: 1920), visibleFrame: visible)
        )
    }

    // MARK: Frame

    func testTheFirstFrameFollowsTheVideosShapeWithinTheScreen() {
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 944)
        let wide = PlayerWindowFrame.initial(videoSize: CGSize(width: 1920, height: 1080), visibleFrame: laptop)
        XCTAssertEqual(wide.size, CGSize(width: 1134, height: 638), "Three quarters of the width, at 16:9")
        XCTAssertEqual(wide.midX, laptop.midX, accuracy: 1)
        XCTAssertEqual(wide.midY, laptop.midY, accuracy: 1)

        let tall = PlayerWindowFrame.initial(videoSize: CGSize(width: 1080, height: 1920), visibleFrame: laptop)
        XCTAssertEqual(tall.size, CGSize(width: 480, height: 708), "Three quarters of the height; wide enough for the controls")

        let unknown = PlayerWindowFrame.initial(videoSize: nil, visibleFrame: laptop)
        XCTAssertEqual(unknown, wide, "Size not read in time: sixteen by nine")
        XCTAssertEqual(PlayerWindowFrame.initial(videoSize: .zero, visibleFrame: laptop), wide)

        let display = CGRect(x: 0, y: 0, width: 5120, height: 2840)
        XCTAssertEqual(
            PlayerWindowFrame.initial(videoSize: CGSize(width: 3840, height: 2160), visibleFrame: display).size,
            CGSize(width: 1600, height: 900), "A big display does not get a window of three quarters of it"
        )

        let small = CGRect(x: 0, y: 0, width: 600, height: 400)
        let fitted = PlayerWindowFrame.initial(videoSize: CGSize(width: 1920, height: 1080), visibleFrame: small)
        XCTAssertEqual(fitted.size, PlayerWindowFrame.minimumSize)
        XCTAssertTrue(small.contains(fitted))
        let tiny = CGRect(x: 0, y: 0, width: 400, height: 240)
        XCTAssertTrue(tiny.contains(PlayerWindowFrame.initial(videoSize: nil, visibleFrame: tiny)), "Never larger than the screen")
    }

    func testFirstFrameMeasuresAllPictureCornersAfterRotation() throws {
        let wide = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(PlayerWindowFrame.transformedPictureSize(wide, by: .identity), wide)
        XCTAssertEqual(
            PlayerWindowFrame.transformedPictureSize(wide, by: .init(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)),
            CGSize(width: 1080, height: 1920)
        )

        // A size vector's x components cancel at 45 degrees; the rectangle
        // really has positive, equal horizontal and vertical extents.
        let angle = CGAffineTransform(rotationAngle: .pi / 4)
        let square = try XCTUnwrap(PlayerWindowFrame.transformedPictureSize(.init(width: 600, height: 600), by: angle))
        XCTAssertEqual(square, CGSize(width: 849, height: 849))
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 944)
        XCTAssertEqual(PlayerWindowFrame.initial(videoSize: square, visibleFrame: visible).size, .init(width: 708, height: 708))

        XCTAssertNil(PlayerWindowFrame.transformedPictureSize(.zero, by: .identity))
        let invalid = CGAffineTransform(a: .infinity, b: 0, c: 0, d: 1, tx: 0, ty: 0)
        XCTAssertNil(PlayerWindowFrame.transformedPictureSize(wide, by: invalid))
        XCTAssertEqual(
            PlayerWindowFrame.initial(videoSize: .init(width: CGFloat.infinity, height: 720), visibleFrame: visible),
            PlayerWindowFrame.initial(videoSize: nil, visibleFrame: visible)
        )
    }

    func testTheWindowOpensWhereItWasLeftIfThatIsStillOnAScreen() {
        XCTAssertNil(PlayerWindowFrame.saved(in: defaults))
        let left = CGRect(x: 200, y: 150, width: 1000, height: 562)
        PlayerWindowFrame.save(left, in: defaults)
        XCTAssertEqual(PlayerWindowFrame.saved(in: defaults), left)

        let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)
        XCTAssertEqual(PlayerWindowFrame.restorable(left, onScreens: [screen]), left)
        XCTAssertNil(PlayerWindowFrame.restorable(left.offsetBy(dx: 3000, dy: 0), onScreens: [screen]),
                     "Its display is gone: SwiftUI's placement stays")
        XCTAssertNil(PlayerWindowFrame.restorable(left.offsetBy(dx: 0, dy: 700), onScreens: [screen]),
                     "Its title edge above the screen cannot be dragged")
        let second = CGRect(x: 1512, y: 0, width: 2560, height: 1415)
        XCTAssertEqual(PlayerWindowFrame.restorable(left.offsetBy(dx: 1600, dy: 0), onScreens: [screen, second]),
                       left.offsetBy(dx: 1600, dy: 0))

        let player = PlayerWindowModel(defaults: defaults, showMainWindow: {})
        XCTAssertEqual(player.placement(in: screen).size, left.size, "Its size, until the window moves it into place")

        PlayerWindowFrame.save(CGRect(x: 0, y: 0, width: 20, height: 10), in: defaults)
        XCTAssertNil(PlayerWindowFrame.saved(in: defaults), "A frame too small to use is ignored")
    }

    func testTheWindowKeepsItsFrameAndIsNotBroughtBackAtLaunch() throws {
        let window = try source("Player/PlayerWindow.swift")
        XCTAssertTrue(window.contains("NSWindow.didEndLiveResizeNotification"))
        XCTAssertTrue(window.contains("NSWindow.willCloseNotification"))
        XCTAssertTrue(window.contains("!window.styleMask.contains(.fullScreen)"), "Not the screen it filled in full screen")
        XCTAssertTrue(window.contains("Self.enableFullScreen(in: window)"), "Window attachment must install the policy")
        let probe = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                             styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        let conflicts: [NSWindow.CollectionBehavior] = [.fullScreenNone, .fullScreenAuxiliary]
        for conflicting in conflicts {
            probe.collectionBehavior = [conflicting, .ignoresCycle]
            PlayerWindowAccessor.AccessorView.enableFullScreen(in: probe)
            let configured = probe.collectionBehavior
            XCTAssertTrue(configured.contains(.fullScreenPrimary))
            XCTAssertFalse(configured.contains(conflicting))
            XCTAssertTrue(configured.contains(.ignoresCycle), "Keep unrelated window behavior")
            PlayerWindowAccessor.AccessorView.enableFullScreen(in: probe)
            XCTAssertEqual(probe.collectionBehavior, configured, "Reattaching is idempotent")
        }
        XCTAssertTrue(window.contains("window.backgroundColor = .black"))
        let app = try source("App.swift")
        XCTAssertTrue(app.contains(".defaultWindowPlacement { _, context in"))
        XCTAssertTrue(app.contains("PlayerWindowModel.shared.placement(in: context.defaultDisplay.visibleRect)"))
        let scene = try XCTUnwrap(app.components(separatedBy: "PlayerWindowScene.id)").last)
        XCTAssertTrue(scene.contains(".windowManagerRole(.principal)"), "An auxiliary window cannot leave full screen")
    }

    // MARK: Inspector

    func testTheTranscriptButtonAndTheMenuOpenTheWindowsOwnInspector() throws {
        let player = PlayerWindowModel(defaults: defaults, showMainWindow: {})
        XCTAssertFalse(player.showsInspector)
        player.toggleInspector()
        XCTAssertTrue(player.showsInspector)
        XCTAssertEqual(player.inspectorRequest?.tab, .transcript, "The button is named for the transcript")
        XCTAssertTrue(defaults.bool(forKey: PlayerWindowModel.showsInspectorKey), "Remembered for the next video")
        player.toggleInspector()
        XCTAssertNil(player.inspectorRequest, "A request no one took goes when the inspector closes")

        player.showInformation()
        XCTAssertTrue(player.showsInspector)
        XCTAssertEqual(player.inspectorRequest?.tab, .info)
        let info = try XCTUnwrap(player.inspectorRequest)
        player.consumeInspectorRequest(id: UUID())
        XCTAssertEqual(player.inspectorRequest, info, "Only its own id takes it")
        player.consumeInspectorRequest(id: info.id)
        XCTAssertNil(player.inspectorRequest)

        player.presentSearch()
        XCTAssertEqual(player.inspectorRequest?.tab, .transcript)
        XCTAssertEqual(player.inspectorRequest?.focusesSearch, true, "Find searches the transcript")

        XCTAssertTrue(PlayerWindowModel(defaults: defaults, showMainWindow: {}).showsInspector, "Next launch too")
    }

    func testTheMenuBarActsOnThePlayersVideoInItsWindow() throws {
        let facts = BrowseCommandAvailability.Facts(
            exists: { _ in true }, isPinned: { _ in false }, hasFile: { _ in true }, hasSourceLink: { _ in true }
        )
        let availability = BrowseCommandTarget.playerAvailability(itemID: a, facts: facts)
        XCTAssertEqual(availability.targets, [a])
        XCTAssertEqual(availability.page, .player)
        XCTAssertFalse(availability.canGoBack, "No page to go back from: Esc and ⌘W close the window")
        XCTAssertFalse(availability.canOpen, "It is already playing")
        XCTAssertFalse(availability.canShowActivity)
        XCTAssertFalse(availability.canArrange(hasWindow: true), "No grid or list to arrange")
        XCTAssertTrue(availability.canToggleInspector(hasWindow: true))
        XCTAssertTrue(BrowseCommandTarget.playerAvailability(itemID: nil, facts: facts).targets.isEmpty)

        let app = try source("App.swift")
        XCTAssertTrue(app.contains("inPlayerWindow: { $0.presentSearch() }"), "⌘F in the player window finds in its transcript")
        let commands = try source("Shell/BrowseCommands.swift")
        XCTAssertTrue(commands.contains("target?.toggleInspector()"), "⌥⌘I toggles the inspector of the window in front")
        XCTAssertTrue(commands.contains("browse.run(entry, confirmTrash: requestTrash, upNext: upNext, player: player)"))
    }

    func testWhatOnlyTheMainWindowShowsBringsItForward() {
        XCTAssertTrue(LibraryWorkspaceModel.ItemAction.login.presentsInMainWindow)
        XCTAssertTrue(LibraryWorkspaceModel.ItemAction.updateComponents.presentsInMainWindow)
        XCTAssertTrue(LibraryWorkspaceModel.ItemAction.downloadAgain.presentsInMainWindow, "New Download with its link")
        XCTAssertFalse(LibraryWorkspaceModel.ItemAction.resume.presentsInMainWindow, "Resuming happens where it is")
        XCTAssertFalse(LibraryWorkspaceModel.ItemAction.play.presentsInMainWindow)

        XCTAssertTrue(BrowseItemCall.showDetail(a).presentsInMainWindow)
        XCTAssertTrue(BrowseItemCall.confirmTrash([a]).presentsInMainWindow)
        XCTAssertTrue(BrowseItemCall.showReprocessOptions(a).presentsInMainWindow)
        XCTAssertFalse(BrowseItemCall.copySourceLink(a).presentsInMainWindow)
        XCTAssertFalse(BrowseItemCall.showInformation(a).presentsInMainWindow, "Show Info opens the player's inspector")

        let opener = Opener()
        let player = makePlayer(opener)
        player.showReprocessOptions(for: a)
        XCTAssertEqual(opener.mainWindowShown, 1, "Reprocess asks for its options in the main window")
    }

    // MARK: Helpers

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/Moongate/" + path), encoding: .utf8)
    }
}
