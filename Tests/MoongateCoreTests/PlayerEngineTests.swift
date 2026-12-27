import AppKit
import AVFoundation
@testable import Moongate
import XCTest

@MainActor
final class PlayerEngineTests: XCTestCase {
    func testKeysAndFocus() {
        func key(_ code: UInt16, _ focus: PlayerKeys.Responder = .other, modifiers: NSEvent.ModifierFlags = [],
                 repeated: Bool = false, keyWindow: Bool = true, sheet: Bool = false, menu: Bool = false,
                 fullScreen: Bool = false) -> PlayerKeys.Action? {
            PlayerKeys.action(keyCode: code, modifiers: modifiers, isRepeat: repeated, responder: focus,
                              windowIsKey: keyWindow, hasSheet: sheet, menuOpen: menu, fullScreen: fullScreen)
        }
        let table: [UInt16: PlayerKeys.Action] = [
            49: .togglePlayback, 123: .skip(-10), 124: .skip(10), 125: .volume(-0.05), 126: .volume(0.05),
            46: .mute, 3: .fullScreen, 53: .close, 48: .wake
        ]
        for (code, action) in table {
            XCTAssertEqual(key(code), action)
            XCTAssertNil(key(code, .textEditor))
            XCTAssertNil(key(code, keyWindow: false))
            XCTAssertNil(key(code, sheet: true))
            XCTAssertNil(key(code, menu: true))
            for flag: NSEvent.ModifierFlags in [.command, .control, .option] {
                XCTAssertNil(key(code, modifiers: flag))
            }
        }
        XCTAssertEqual(key(53, fullScreen: true), .fullScreen)
        XCTAssertEqual(key(48, modifiers: .shift), .wake)
        for code: UInt16 in [123, 124, 125, 126] {
            XCTAssertNil(key(code, .slider))
            XCTAssertNil(key(code, .list))
            XCTAssertEqual(key(code, repeated: true), table[code])
        }
        for code: UInt16 in [49, 46, 3, 53] { XCTAssertNil(key(code, repeated: true)) }
        XCTAssertNil(key(49, .control))
        XCTAssertEqual(key(49, .list), .togglePlayback)
        XCTAssertEqual(PlayerKeys.responder(NSSlider()), .slider)
        XCTAssertEqual(PlayerKeys.responder(NSTableView()), .list)
    }

    func testUnmuteIsHeardAfterTheVolumeWasTurnedToZero() throws {
        let name = "PlayerEngineTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let session = PlaybackSession(defaults: defaults)
        session.setVolume(0)
        XCTAssertTrue(session.isSilent)
        XCTAssertFalse(session.isMuted)
        session.toggleMute()
        XCTAssertEqual(session.volume, 0.5)
        XCTAssertFalse(session.isSilent)
        session.toggleMute()
        XCTAssertTrue(session.isMuted)
        XCTAssertEqual(session.volume, 0.5, "Muting keeps the volume for later")
        session.setVolume(0)
        session.toggleMute()
        XCTAssertFalse(session.isMuted)
        XCTAssertEqual(session.volume, 0.5)
    }

    func testAFocusedControlTakesItsOwnKeys() {
        func key(_ code: UInt16, _ focus: PlayerKeys.Responder = .other, bar: PlayerKeys.BarFocus?) -> PlayerKeys.Action? {
            PlayerKeys.action(keyCode: code, modifiers: [], isRepeat: false, responder: focus,
                              windowIsKey: true, hasSheet: false, menuOpen: false, fullScreen: false, barFocus: bar)
        }
        XCTAssertNil(key(49, bar: .button), "Space presses the button")
        XCTAssertEqual(key(49, bar: .volume), .togglePlayback)
        for code: UInt16 in 123...126 {
            XCTAssertNil(key(code, bar: .volume), "The arrows turn the volume")
            XCTAssertNotNil(key(code, bar: .button))
            XCTAssertNil(key(code, .control, bar: nil), "The inspector's own controls")
        }
        for bar: PlayerKeys.BarFocus in [.button, .volume] {
            XCTAssertEqual(key(46, bar: bar), .mute)
            XCTAssertEqual(key(3, bar: bar), .fullScreen)
            XCTAssertEqual(key(53, bar: bar), .close)
            XCTAssertEqual(key(48, bar: bar), .wake)
        }
    }

    func testIdleDeadlinesAndHolds() {
        let model = PlayerControlsModel()
        for (picture, playing) in [(false, true), (true, false), (false, false)] {
            model.playback(hasPicture: picture, playing: playing, now: 0)
            model.exited(now: 1)
            model.expire(now: 50)
            XCTAssertTrue(model.isVisible)
            XCTAssertNil(model.deadline)
        }
        model.playback(hasPicture: true, playing: true, now: 60)
        model.expire(now: 62.499)
        XCTAssertTrue(model.isVisible)
        model.expire(now: 62.5)
        XCTAssertFalse(model.isVisible)
        model.moved(to: .zero, now: 63)
        model.exited(now: 64)
        model.expire(now: 64.499)
        XCTAssertTrue(model.isVisible)
        model.expire(now: 64.5)
        XCTAssertFalse(model.isVisible)
        model.wake(now: 65)
        model.moved(to: .zero, now: 67)
        model.expire(now: 67.5)
        XCTAssertTrue(model.isVisible)
        XCTAssertEqual(model.deadline, 69.5)
        for reason: PlayerControlsHold in [.drag, .hover, .menu, .focus, .accessibility] {
            model.hold(reason, true, now: 70)
            model.expire(now: 90)
            XCTAssertTrue(model.isVisible)
            XCTAssertNil(model.deadline)
            model.hold(reason, false, now: 91)
            XCTAssertEqual(model.deadline, 93.5)
        }
        model.hold(.drag, true, now: 95)
        model.hold(.menu, true, now: 96)
        model.hold(.drag, false, now: 97)
        XCTAssertNil(model.deadline)
        model.hold(.hover, true, now: 98)
        model.hold(.drag, true, now: 99)
        model.reset(now: 100)
        XCTAssertEqual(model.deadline, 102.5)
        model.voiceOver(true, now: 101)
        model.click(at: .zero, wasVisible: true, now: 102)
        model.expire(now: 120)
        XCTAssertTrue(model.isVisible)
        model.voiceOver(false, now: 121)
        XCTAssertEqual(model.deadline, 123.5)
    }

    func testClickAtRestWhilePlayingAndPaused() {
        for playing in [true, false] {
            let model = PlayerControlsModel()
            model.playback(hasPicture: true, playing: playing, now: 1)
            model.click(at: .zero, wasVisible: true, now: 2)
            model.moved(to: CGPoint(x: 4, y: 0), now: 3)
            XCTAssertFalse(model.isVisible)
            model.moved(to: CGPoint(x: 4, y: 1), now: 4)
            XCTAssertTrue(model.isVisible)
            model.click(at: .zero, wasVisible: true, now: 5)
            model.click(at: .zero, wasVisible: false, now: 6)
            XCTAssertTrue(model.isVisible)
            model.click(at: .zero, wasVisible: true, now: 7)
            model.wake(now: 8)
            XCTAssertTrue(model.isVisible)
        }
    }

    func testOnlyOverlappingCuesMove() {
        let bar = CGRect(x: 40, y: 20, width: 400, height: 62)
        func lift(_ bottom: Double, top: Bool = false, visible: Bool = true) -> Double {
            SubtitleClearance.lift(bar: visible ? bar : nil, alignsTop: top, bottom: bottom, height: 15)
        }
        XCTAssertEqual(lift(10), 84)
        XCTAssertEqual(lift(5), 0)
        XCTAssertEqual(lift(82), 0)
        XCTAssertEqual(lift(83), 0)
        XCTAssertEqual(lift(60, top: true), 0)
        XCTAssertEqual(lift(60, visible: false), 0)
    }

    func testVolumeAndScrubAcrossPlayers() throws {
        let suite = "PlayerEngineTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = PlaybackSession(defaults: defaults)
        session.setVideo(URL(fileURLWithPath: "/nonexistent-1.mp4"), hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 100)
        session.showClock(true)
        session.updateTime(3)
        XCTAssertEqual(session.clock.seconds, 3)
        session.showClock(false)
        session.updateTime(7)
        XCTAssertEqual(session.clock.seconds, 3)
        session.showClock(true)
        session.setVolume(2)
        XCTAssertEqual(session.volume, 1)
        session.setVolume(-1)
        XCTAssertEqual(session.volume, 0)
        session.toggleMute()
        session.setVolume(0.5)
        XCTAssertFalse(session.isMuted)
        session.toggleMute()
        XCTAssertEqual(defaults.double(forKey: "player.volume"), 0.5)
        XCTAssertTrue(defaults.bool(forKey: "player.muted"))
        XCTAssertTrue(PlaybackSession(defaults: defaults).isMuted)
        XCTAssertEqual(PlaybackSession(defaults: defaults).volume, 0.5)
        let player = try XCTUnwrap(session.player)
        var seeks: [Double] = []
        var tolerances: [CMTime] = []
        var finishes: [@MainActor (Bool) -> Void] = []
        session.scrubSeeker = { _, target, tolerance, done in
            seeks.append(target)
            tolerances.append(tolerance)
            finishes.append(done)
        }
        player.play()
        session.scrub(10)
        session.scrub(20)
        session.scrub(30)
        session.updateTime(1)
        XCTAssertEqual(session.clock.seconds, 30)
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(seeks, [10])
        finishes.removeFirst()(true)
        XCTAssertEqual(seeks, [10, 30])
        session.scrub(35)
        session.endScrub(40)
        session.finishInterruptedScrub()
        XCTAssertEqual(session.clock.seconds, 40)
        XCTAssertEqual(seeks, [10, 30])
        finishes.removeFirst()(false)
        XCTAssertEqual(seeks, [10, 30, 40])
        XCTAssertGreaterThan(tolerances[0].seconds, 0)
        XCTAssertEqual(tolerances.last, .zero)
        session.finishInterruptedScrub()
        XCTAssertEqual(player.rate, 0)
        finishes.removeFirst()(true)
        XCTAssertEqual(player.rate, 1)
        session.pause()
        session.endScrub(50)
        finishes.removeFirst()(true)
        XCTAssertEqual(player.rate, 0)
        // A jump while the scrub is still landing replaces it and plays on.
        player.play()
        session.scrub(51)
        session.endScrub(52)
        XCTAssertEqual(player.rate, 0)
        XCTAssertTrue(session.togglePauses, "The button says Pause: playback is about to go on")
        session.seek(to: 70)
        XCTAssertEqual(player.rate, 1)
        finishes.removeFirst()(true)
        XCTAssertTrue(finishes.isEmpty)
        XCTAssertEqual(player.rate, 1)
        // Pausing in that moment pauses, and a jump then does not play.
        session.scrub(71)
        session.endScrub(72)
        session.togglePlayback()
        XCTAssertFalse(session.togglePauses)
        session.seek(to: 73)
        XCTAssertEqual(player.rate, 0)
        finishes.removeFirst()(true)
        XCTAssertEqual(player.rate, 0)
        player.play()
        session.scrub(55)
        session.endScrub(60)
        session.setVideo(URL(fileURLWithPath: "/nonexistent-2.mp4"), hasBurnedSubtitles: false)
        finishes.removeFirst()(true)
        XCTAssertTrue(finishes.isEmpty)
        XCTAssertEqual(session.player?.volume, 0.5)
        XCTAssertEqual(session.player?.isMuted, true)
        XCTAssertEqual(session.player?.rate, 0)
    }
}
