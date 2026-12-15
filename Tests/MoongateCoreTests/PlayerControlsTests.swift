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

    func testEscLeavesFullScreenBeforeGoingBackOnePage() throws {
        XCTAssertEqual(PlayerEscape.decide(isFullScreen: true), .exitFullScreen)
        XCTAssertEqual(PlayerEscape.decide(isFullScreen: false), .goBack)

        let page = try source("Player/PlayerPage.swift")
        XCTAssertTrue(page.contains(".onExitCommand(perform: leaveOnEscape)"))
        let leave = try XCTUnwrap(page.range(of: "private func leaveOnEscape()").map { String(page[$0.upperBound...].prefix(400)) })
        XCTAssertTrue(leave.contains("case .goBack: browse.goBack()"), "One page back, not to the root")
        XCTAssertTrue(leave.contains("window?.toggleFullScreen(nil)"))
        XCTAssertFalse(page.contains("browse.path = []"))
    }

    // MARK: Sidebar and full screen

    func testTheSidebarFoldsForThePlayerAndComesBackAsItWas() {
        var sidebar = PlayerSidebar()
        XCTAssertEqual(sidebar.update(isPlayer: true, current: .all), .detailOnly)
        XCTAssertEqual(sidebar.update(isPlayer: false, current: .detailOnly), .all, "Back as it was")

        XCTAssertEqual(sidebar.update(isPlayer: true, current: .detailOnly), .detailOnly)
        XCTAssertEqual(sidebar.update(isPlayer: false, current: .detailOnly), .detailOnly, "Closed before, closed after")

        XCTAssertEqual(sidebar.update(isPlayer: true, current: .automatic), .detailOnly)
        XCTAssertEqual(sidebar.update(isPlayer: false, current: .all), .all, "Opened by hand on the player: it stays")
        XCTAssertEqual(sidebar.update(isPlayer: false, current: .automatic), .automatic, "Nothing remembered: as it is")
    }

    func testOnlyThePlayerHidesTheToolbarInFullScreen() throws {
        let shell = try source("Shell/BrowseShell.swift")
        XCTAssertTrue(shell.contains(".windowToolbarFullScreenVisibility(browse.page == .player ? .onHover : .automatic)"),
                      "The library keeps its toolbar in full screen")
        XCTAssertTrue(shell.contains("NavigationSplitView(columnVisibility: $columnVisibility)"))
        XCTAssertTrue(shell.contains("playerSidebar.update(isPlayer: isPlayer, current: columnVisibility)"))
    }

    // MARK: Toolbar

    func testThePlayersToolbarIsSubtitlesShareTranscriptWithoutTheSite() throws {
        let page = try source("Player/PlayerPage.swift")
        XCTAssertFalse(page.contains(".navigationSubtitle("), "No site under the title")
        XCTAssertTrue(page.contains("SubtitleMenu(session: session, inProgress: subtitlesInProgress?.step)"))
        XCTAssertFalse(page.contains(".pickerStyle(.segmented)"), "One subtitle menu, not four segments")
        XCTAssertTrue(page.contains("systemImage: \"captions.bubble\""))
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
