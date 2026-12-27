import AppKit
@testable import Moongate
import MoongateCore
import SwiftUI
import XCTest

@MainActor
final class PlayerTransportBarTests: XCTestCase {
    private func layout(_ width: CGFloat, lines: Bool = true, airPlay: Bool = true) -> PlayerTransportLayout {
        PlayerTransportLayout(availableWidth: width, canStepLines: lines, canAirPlay: airPlay)
    }

    // MARK: Layout

    func testNothingIsSqueezedAtAnyWidth() {
        for width in stride(from: CGFloat(220), through: 3200, by: 1) {
            for (lines, airPlay) in [(true, true), (true, false), (false, true), (false, false)] {
                let layout = layout(width, lines: lines, airPlay: airPlay)
                let used = layout.horizontalPadding * 2 + layout.leadingWidth + layout.centerWidth + layout.trailingWidth
                XCTAssertLessThanOrEqual(used, layout.width, "\(width)")
                if width >= 292 { XCTAssertLessThanOrEqual(layout.requiredWidth, layout.width, "\(width)") }
                XCTAssertLessThanOrEqual(layout.width, width - PlayerTransportLayout.margin * 2, "\(width)")
                for control in [PlayerTransportControl.scrubber, .skipBack, .play, .skipForward, .subtitles, .fullScreen] {
                    XCTAssertTrue(layout.shows(control), "\(control) at \(width)")
                }
                XCTAssertEqual(layout.shows(.previousLine), layout.shows(.nextLine))
            }
        }
    }

    func testEveryTargetIsLargeEnoughToPress() {
        for width in [CGFloat(260), 480, 720, 3000] {
            let layout = layout(width)
            XCTAssertGreaterThanOrEqual(layout.buttonSize, 28)
            XCTAssertGreaterThanOrEqual(layout.scrubberHeight, 28)
            XCTAssertGreaterThan(layout.playSize, layout.buttonSize)
        }
    }

    func testWhatEachWidthShows() {
        XCTAssertEqual(layout(720).controls, [
            .scrubber, .mute, .volume, .previousLine, .skipBack, .play, .skipForward, .nextLine,
            .subtitles, .speed, .airPlay, .transcript, .fullScreen,
        ])
        XCTAssertEqual(layout(480).controls, [
            .scrubber, .mute, .volume, .skipBack, .play, .skipForward, .subtitles, .speed, .transcript, .fullScreen,
        ])
        XCTAssertFalse(layout(1100, lines: false).shows(.nextLine))
        XCTAssertFalse(layout(1100, airPlay: false).shows(.airPlay))
    }

    func testBigScreensGetABiggerBarWithALimit() {
        XCTAssertEqual(layout(1400).width, 800)
        XCTAssertEqual(layout(1400).scale, 1)
        XCTAssertEqual(layout(2800).scale, 1.4, accuracy: 0.001)
        XCTAssertEqual(layout(5000).width, 1120, accuracy: 0.001)
    }

    // MARK: Text

    func testRemainingTimeAddsUpWithElapsedTime() {
        XCTAssertEqual(PlayerTransportText.remaining(754.9, of: 2843.4), "\u{2212}34:49")
        XCTAssertEqual(PlayerTransportText.remaining(4021, of: 9312), "\u{2212}1:28:11")
        XCTAssertEqual(PlayerTransportText.remaining(100, of: 99), "\u{2212}0:00")
    }

    func testPreviewLinePutsTheTranslationFirstOnOneLineEach() {
        XCTAssertEqual(PlayerTransportText.line(translation: "好，\n走吧", original: "OK,\nlet's go"), "好， 走吧\nOK, let's go")
        XCTAssertEqual(PlayerTransportText.line(translation: nil, original: "OK"), "OK")
        XCTAssertNil(PlayerTransportText.line(translation: "", original: nil))
    }

    func testSpeedIsWrittenWithoutTrailingZeros() {
        XCTAssertEqual([0.5, 1, 1.25, 1.5, 2].map(PlayerTransportText.speed), ["0.5×", "1×", "1.25×", "1.5×", "2×"])
    }

    // MARK: Preview

    func testPreviewPictureKeepsTheVideosProportionsAndStaysSmall() {
        for width: CGFloat in [360, 480, 720, 1200, 2800] {
            let layout = PlayerTransportLayout(availableWidth: width, canStepLines: true, canAirPlay: true)
            for video in [CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920), CGSize(width: 2390, height: 1000)] {
                let size = layout.previewPicture(for: video)
                XCTAssertEqual(size.width / size.height, video.width / video.height, accuracy: 0.05)
                XCTAssertLessThanOrEqual(size.height, 176 * layout.scale + 1)
                XCTAssertLessThanOrEqual(size.width, layout.width)
            }
            XCTAssertGreaterThan(layout.previewPicture(for: nil).width, 100)
        }
    }

    func testPreviewPicturesSkipToTheNewestPlace() async throws {
        let picture = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        let asked = Asked()
        let frames = PlayerPreviewFrames { seconds in
            await asked.add(seconds)
            try? await Task.sleep(for: .milliseconds(20))
            return picture
        }
        for seconds in [1.0, 2, 3, 4.1] { frames.show(seconds) }
        for _ in 0..<100 where await asked.times.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(60))
        var times = await asked.times
        XCTAssertEqual(times, [1, 4], "The places passed on the way are not drawn")
        XCTAssertNotNil(frames.image)
        frames.hide()
        XCTAssertNil(frames.image)
        frames.show(4.3)
        XCTAssertNotNil(frames.image, "Kept")
        times = await asked.times
        XCTAssertEqual(times.count, 2)
        // Leaving before it is ready shows nothing afterwards.
        frames.show(9)
        frames.hide()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(frames.image)
    }

    func testALateOrMissingPictureNeverStandsAtAnotherPlace() async throws {
        func picture(_ width: Int) -> CGImage? {
            CGContext(data: nil, width: width, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        // Each picture is ready only when the test hands it over.
        let maker = HeldPictures()
        let frames = PlayerPreviewFrames { await maker.make($0) }

        frames.show(90)
        try await maker.waitForRequest(1)
        frames.show(1)
        await maker.finish(nil)
        try await maker.waitForRequest(2)
        await maker.finish(picture(1))
        try await waitFor { frames.image?.width == 1 }
        XCTAssertFalse(frames.isUnavailable, "One place without a picture does not end the others")

        frames.show(2)
        try await maker.waitForRequest(3)
        frames.show(1)
        await maker.finish(picture(2))
        // Time for the late picture to arrive; it must change nothing.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(frames.image?.width, 1, "A late picture of a place already left")
        frames.show(91)
        try await maker.waitForRequest(4)
        await maker.finish(nil)
        try await waitFor { frames.isUnavailable }
        XCTAssertNil(frames.image, "The words alone")

        frames.show(3)
        try await maker.waitForRequest(5)
        await maker.finish(picture(3))
        try await waitFor { frames.image?.width == 3 }
        XCTAssertFalse(frames.isUnavailable)
    }

    func testAFileWithoutAnyPictureIsNotAskedForever() async throws {
        let maker = HeldPictures()
        let frames = PlayerPreviewFrames { await maker.make($0) }
        for second in 1...3 {
            frames.show(Double(second))
            try await maker.waitForRequest(second)
            await maker.finish(nil)
            try await waitFor { frames.failed.count == second }
            XCTAssertTrue(frames.isUnavailable)
            frames.hide()
        }
        for second in 4...8 {
            frames.show(Double(second))
            XCTAssertTrue(frames.isUnavailable)
        }
        try await Task.sleep(for: .milliseconds(50))
        let count = await maker.requests
        XCTAssertEqual(count, 3)
    }

    private func waitFor(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    private actor HeldPictures {
        private(set) var requests = 0
        private var held: CheckedContinuation<CGImage?, Never>?

        func make(_ seconds: Double) async -> CGImage? {
            await withCheckedContinuation { held = $0; requests += 1 }
        }

        func finish(_ picture: CGImage?) {
            held?.resume(returning: picture)
            held = nil
        }

        func waitForRequest(_ number: Int) async throws {
            for _ in 0..<1_000 where requests < number { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(requests, number)
        }
    }

    func testAFileWithoutPicturesFallsBackToTheWords() async throws {
        let frames = PlayerPreviewFrames(url: URL(fileURLWithPath: "/nonexistent.mp4"))
        frames.show(1)
        for _ in 0..<200 where !frames.isUnavailable { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(frames.isUnavailable)
    }

    private actor Asked {
        var times: [Double] = []
        func add(_ seconds: Double) { times.append(seconds) }
    }

    func testPreviewStaysInsideTheBar() {
        let centre = PlayerTransportPreviewPosition.centre
        XCTAssertEqual(centre(0, 200, 800), 100)
        XCTAssertEqual(centre(400, 200, 800), 400)
        XCTAssertEqual(centre(800, 200, 800), 700)
        XCTAssertEqual(centre(10, 500, 448), 224)
    }

    // MARK: Holds

    func testHoldsAreReportedOnceAndAllGivenBack() {
        var log: [String] = []
        let holds = PlayerTransportHolds()
        holds.report = { log.append("\($0) \($1)") }
        holds.set(.hover, true)
        holds.set(.hover, true)
        holds.set(.drag, false)
        XCTAssertEqual(log, ["hover true"])

        let first = NSObject(), second = NSObject()
        holds.menu(first, isOpen: true)
        holds.menu(second, isOpen: true)
        holds.menu(first, isOpen: false)
        XCTAssertEqual(log, ["hover true", "menu true"])

        holds.releaseAll()
        XCTAssertEqual(Set(log.dropFirst(2)), ["hover false", "menu false"])
        holds.menu(second, isOpen: false)
        XCTAssertEqual(log.count, 4)
    }

    // MARK: The bar in a window

    /// Counts as the front window without taking the front.
    private final class TestWindow: NSWindow {
        var isFront = false
        override var isKeyWindow: Bool { isFront }
    }

    private final class Record {
        var scrubs: [Double] = []
        var ends: [Double] = []
        var volumes: [Double] = []
        var holds: [String] = []
        var bodies = 0
    }

    private func host(_ state: PlayerTransportState, clock: PlayerClock, record: Record) -> TestWindow {
        let bar = PlayerTransportBar(
            state: state, clock: clock,
            actions: PlayerTransportActions(scrub: { record.scrubs.append($0) }, endScrub: { record.ends.append($0) }, setVolume: { record.volumes.append($0) }),
            availableWidth: 720, hold: { record.holds.append("\($0) \($1)") }
        ) {
            let _ = record.bodies += 1
            Color.clear
        }
        let window = TestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 200), styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: bar.environmentObject(Localizer(language: .en)))
        settle(window)
        return window
    }

    private func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func scrubber(in window: NSWindow) throws -> PlayerTransportTrackInput.InputView {
        try XCTUnwrap(tracks(in: window).last)
    }

    /// The volume's, then the scrubber's.
    private func tracks(in window: NSWindow) -> [PlayerTransportTrackInput.InputView] {
        func all(_ view: NSView) -> [PlayerTransportTrackInput.InputView] {
            (view as? PlayerTransportTrackInput.InputView).map { [$0] } ?? view.subviews.flatMap(all)
        }
        return window.contentView.map { all($0).sorted { $0.bounds.width < $1.bounds.width } } ?? []
    }

    private func event(_ type: NSEvent.EventType, _ fraction: CGFloat, on view: NSView) throws -> NSEvent {
        let place = view.convert(NSPoint(x: view.bounds.width * fraction, y: view.bounds.midY), to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: place, modifierFlags: [], timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    func testPressSeeksAtOnceDragFollowsAndReleaseLands() throws {
        let record = Record()
        let window = host(PlayerTransportState(duration: 1000), clock: PlayerClock(), record: record)
        let track = try scrubber(in: window)
        XCTAssertFalse(track.mouseDownCanMoveWindow)
        XCTAssertTrue(track.acceptsFirstMouse(for: nil))

        track.mouseDown(with: try event(.leftMouseDown, 0.5, on: track))
        track.mouseDragged(with: try event(.leftMouseDragged, 1.5, on: track))
        track.mouseUp(with: try event(.leftMouseUp, 0.25, on: track))
        XCTAssertEqual(record.scrubs.first ?? -1, 500, accuracy: 0.5)
        XCTAssertEqual(record.scrubs.dropFirst().first ?? -1, 1000, accuracy: 0.5)
        XCTAssertEqual(record.ends.count, 1)
        XCTAssertEqual(record.ends.first ?? -1, 250, accuracy: 0.5)
        XCTAssertEqual(record.holds, ["drag true", "drag false"])
    }

    func testBarThatGoesDuringADragLandsAndLetsGo() throws {
        let record = Record()
        let window = host(PlayerTransportState(duration: 1000), clock: PlayerClock(), record: record)
        let track = try scrubber(in: window)
        track.mouseDown(with: try event(.leftMouseDown, 0.5, on: track))
        window.contentView = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(record.ends.count, 1)
        XCTAssertEqual(record.holds, ["drag true", "drag false"])
    }

    func testAMenuKeepsTheControlsOnlyInTheFrontWindow() {
        let center = NotificationCenter.default
        let record = Record()
        let window = host(PlayerTransportState(duration: 1000), clock: PlayerClock(), record: record)
        let menu = NSMenu()
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        XCTAssertEqual(record.holds, [], "another window's menu")

        window.isFront = true
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertEqual(record.holds, ["menu true", "menu false"])
    }

    func testTurningUpAMutedVolumeStartsFromZero() throws {
        let record = Record()
        let window = host(PlayerTransportState(duration: 1000, volume: 0.7, isMuted: true), clock: PlayerClock(), record: record)
        let track = try XCTUnwrap(tracks(in: window).first)
        track.mouseDown(with: try event(.leftMouseDown, 0.25, on: track))
        XCTAssertEqual(record.volumes.first, 0)
        XCTAssertEqual(record.volumes.last ?? -1, 0.25, accuracy: 0.01)
        track.mouseUp(with: try event(.leftMouseUp, 0.25, on: track))
        XCTAssertEqual(record.holds, ["drag true", "drag false"])
    }

    func testUnknownLengthCannotBeScrubbed() throws {
        let record = Record()
        let window = host(PlayerTransportState(duration: nil), clock: PlayerClock(), record: record)
        let track = try scrubber(in: window)
        track.mouseDown(with: try event(.leftMouseDown, 0.5, on: track))
        track.mouseUp(with: try event(.leftMouseUp, 0.5, on: track))
        XCTAssertTrue(record.scrubs.isEmpty && record.ends.isEmpty && record.holds.isEmpty)
    }

    func testATickDoesNotRedrawTheBar() {
        let record = Record()
        let clock = PlayerClock()
        let window = host(PlayerTransportState(duration: 1000), clock: clock, record: record)
        let before = record.bodies
        XCTAssertGreaterThan(before, 0)
        for second in 1 ... 5 {
            clock.seconds = Double(second)
            settle(window)
        }
        XCTAssertEqual(record.bodies, before)
    }
}
