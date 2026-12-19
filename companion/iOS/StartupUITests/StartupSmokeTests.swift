import XCTest
import CoreGraphics
import ImageIO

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

    @MainActor
    func testSavedLocalClipActuallyPlays() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = []
        app.launchEnvironment = [:]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let library = app.tabBars.buttons["资料库"]
        XCTAssertTrue(library.wait(for: \.isHittable, toEqual: true, timeout: 12),
                      "No stock Library tab; a missing/replaced seed or an unexpected launch modal is not a pass.")
        XCTAssertFalse(app.staticTexts["欢迎使用月之门"].isHittable, "The seeded app must take its stock returning-library route.")
        library.tap()
        XCTAssertTrue(library.wait(for: \.isSelected, toEqual: true, timeout: 8))
        XCTAssertTrue(app.navigationBars["资料库"].waitForExistence(timeout: 8))
        let clip = "Moongate CI Local Clip"
        let card = app.buttons[clip]
        XCTAssertTrue(card.wait(for: \.isHittable, toEqual: true, timeout: 10),
                      "The existing kept-record decoder did not present the seeded Library card.")
        XCTAssertTrue(card.frame.width >= 60 && card.frame.height >= 60,
                      "The seeded Library card does not expose a normal-sized picture.")
        // Hit the real picture area, away from the overflowing trailing menu
        // on the title; this is still the stock Library card, not a test route.
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.25)).tap()

        let collapse = app.buttons["收起"]
        let title = app.staticTexts[clip]
        let clock = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", argumentArray: ["播放进度"])
        ).firstMatch
        let spinner = app.descendants(matching: .any).matching(identifier: "正在加载").firstMatch
        let failure = app.staticTexts.matching(NSPredicate(
            format: "label IN %@", argumentArray: [Self.stockPlayerErrors]
        )).firstMatch
        guard collapse.wait(for: \.isHittable, toEqual: true, timeout: 6),
              title.waitForExistence(timeout: 3) else {
            XCTFail("Stock player cover not proven. " + Self.playerRouteReceipt(
                app, collapse: collapse, title: title, clock: clock, failure: failure, rowY: nil))
            return
        }
        print("MOONGATE-XCUI: real player cover and seeded title witnessed.")

        // Observe the real clock before additional transport queries use up
        // the short clip's playing time. A Pause icon alone is not autoplay.
        let autoplay = Self.clockAdvances(clock, in: app, within: 6)

        // The mini-player can leave duplicate Play/Pause and Forward nodes.
        // Only the full transport has Back. Reuse its measured frame; the
        // two actual checked Forward presses below prove that control.
        guard let back = Self.fullRowControl("后退 10 秒", in: app, rowY: nil) else {
            XCTFail("The live full-player Back control was not available after the clock observation. " + Self.playerRouteReceipt(
                app, collapse: collapse, title: title, clock: clock, failure: failure, rowY: nil))
            return
        }
        var rowY = back.frame.midY
        let play = { Self.fullRowButton("播放", in: app, rowY: rowY) }
        let pause = { Self.fullRowButton("暂停", in: app, rowY: rowY) }
        let forward = { Self.fullRowButton("前进 10 秒", in: app, rowY: rowY) }
        var pauseTarget = pause()
        if autoplay {
            print("MOONGATE-XCUI: automatic advancing clock confirmed before manual Play.")
        } else {
            print("MOONGATE-XCUI: card autoplay not demonstrated; only a successful manual path can be reported.")
        }
        if !autoplay || pauseTarget == nil {
            // A slow automation host can arrive after the short movie ends.
            // Manual activation is allowed only with the genuine visible Play
            // control, and never by pressing the real application's Retry.
            guard !failure.exists, !spinner.exists, let startButton = play() else {
                XCTFail("No qualified user Play control after the observed start. " + Self.playerRouteReceipt(
                    app, collapse: collapse, title: title, clock: clock, failure: failure, rowY: rowY))
                return
            }
            startButton.tap()
            print("MOONGATE-XCUI: explicitly tapped the full player’s manual Play.")
            XCTAssertTrue(Self.clockAdvances(clock, in: app, within: 6),
                          "The real clock did not advance after manual Play.")
            pauseTarget = pause()
        }
        guard !failure.exists, let pauseTarget else {
            XCTFail("No hittable exact full-player Pause after actual clock movement. " + Self.playerRouteReceipt(
                app, collapse: collapse, title: title, clock: clock, failure: failure, rowY: rowY))
            return
        }
        pauseTarget.tap()
        XCTAssertTrue(Self.eventually(for: 6) { play() != nil }, "Pause did not reveal Play.")
        var held = try XCTUnwrap(Self.heardSecond(clock))
        if !(2...9).contains(held) {
            // The stock scrubber seeks by relative drag, not by absolute tap.
            // A displayed second is rounded; aim for 5s, centered in the
            // fixture's safe 2–9s window, and verify it after the gesture.
            let shift = CGFloat(Double(5 - held) / 36)
            let startX: CGFloat = shift < 0 ? 0.94 : 0.12
            let endX = startX + shift
            XCTAssertTrue(clock.isHittable && clock.frame.width >= 100 && (0.05...0.95).contains(endX),
                          "No safe native timeline drag to the first fixture phase.")
            let from = clock.coordinate(withNormalizedOffset: CGVector(dx: startX, dy: 0.35))
            let to = clock.coordinate(withNormalizedOffset: CGVector(dx: endX, dy: 0.35))
            from.press(forDuration: 0.12, thenDragTo: to)
            XCTAssertTrue(Self.eventually(for: 5) {
                guard play() != nil, let observed = Self.heardSecond(clock) else { return false }
                return (4...6).contains(observed)
            }, "A real scrub to the first phase did not settle near five seconds.")
            held = try XCTUnwrap(Self.heardSecond(clock))
        }
        XCTAssertTrue((2...9).contains(held))
        XCTAssertTrue(Self.staysPaused(clock: clock, playVisible: { play() != nil }, near: held),
                      "At least 2.2 seconds of sampled clock readings while Play is enabled must stay within one integer second.")
        var firstBand: Int?
        XCTAssertTrue(Self.eventually(for: 5) {
            guard play() != nil, let observed = Self.heardSecond(clock), abs(observed - held) <= 1 else { return false }
            firstBand = Self.barBand([0, 1, 2])
            return firstBand != nil
        }, "Expected rendered red-green-blue video bars while paused, not a black layer or static controls.")
        let pictureBand = try XCTUnwrap(firstBand)

        var seekFrom = try XCTUnwrap(Self.heardSecond(clock))
        // Each press has a separate native decoded phase. An optimistic
        // clock change cannot stand in for either actual seek.
        for (index, colors) in [[2, 0, 1], [1, 2, 0]].enumerated() {
            XCTAssertTrue(play() != nil)
            let forwardButton = try XCTUnwrap(forward(), "The full player's Forward is not hittable.")
            forwardButton.tap()
            let start = seekFrom
            let expected = (start + 8)...(start + 12)
            XCTAssertTrue(Self.eventually(for: 7) {
                guard play() != nil, let seconds = Self.heardSecond(clock), expected.contains(seconds) else { return false }
                return Self.barBand(colors, near: pictureBand) != nil
            }, "Forward press \(index + 1) never presented its own decoded palette near the ten-second target.")
            seekFrom = try XCTUnwrap(Self.heardSecond(clock))
            XCTAssertTrue(expected.contains(seekFrom))
            XCTAssertTrue(Self.staysPaused(clock: clock, playVisible: { play() != nil }, near: seekFrom),
                          "Forward press \(index + 1) moved out of its paused rendered phase.")
        }
        XCTAssertGreaterThanOrEqual(seekFrom, 19)

        // The movie is already paused at a proved, decoded seek destination.
        // Go through the real tab accessory without risking the short clip
        // reaching EOF while hosted accessibility queries settle.
        XCTAssertTrue(collapse.isHittable)
        collapse.tap()
        XCTAssertTrue(collapse.waitForNonExistence(timeout: 6), "收起 did not dismiss the full player.")
        var miniOpen: XCUIElement?
        XCTAssertTrue(Self.eventually(for: 6) {
            guard app.state == .runningForeground,
                  library.isHittable, library.isSelected,
                  app.navigationBars["资料库"].exists else { return false }
            miniOpen = Self.pausedDockedTitle(clip, in: app, by: library)
            return miniOpen != nil
        }, "Library did not show the seeded clip in a paused mini-player.")
        let openMiniPlayer = try XCTUnwrap(miniOpen)
        openMiniPlayer.tap()
        XCTAssertTrue(collapse.wait(for: \.isHittable, toEqual: true, timeout: 6),
                      "Opening the mini-player did not present the full player.")
        let reopenedBack = try XCTUnwrap(Self.fullRowButton("后退 10 秒", in: app, rowY: nil),
                                        "The reopened player has no full transport row.")
        rowY = reopenedBack.frame.midY
        XCTAssertTrue(Self.eventually(for: 5) {
            guard app.state == .runningForeground, !failure.exists, play() != nil,
                  let seconds = Self.heardSecond(clock), abs(seconds - seekFrom) <= 1 else { return false }
            return Self.barBand([1, 2, 0], near: pictureBand) != nil
        }, "The reopened clip lost its paused position or previously decoded video phase.")
        XCTAssertTrue(Self.staysPaused(clock: clock, playVisible: { play() != nil }, near: seekFrom),
                      "The reopened clip did not stay paused.")
        print("MOONGATE-XCUI: real paused clip docked and reopened at its decoded seek position.")

        let resume = try XCTUnwrap(play(), "The paused full player has no hittable Play.")
        resume.tap()
        XCTAssertTrue(Self.eventually(for: 5) { pause() != nil })
        XCTAssertTrue(Self.eventually(for: 5) {
            guard let seconds = Self.heardSecond(clock) else { return false }
            return seconds >= seekFrom + 2 && seconds <= 35
        }, "Playing again did not advance from the new position.")
        XCTAssertEqual(app.state, .runningForeground)
    }

    private static let stockPlayerErrors = [
        "连不上 Mac，视频没有加载出来", "连接太慢，视频没有加载出来",
        "这个视频暂时不能在手机上播放", "视频没有加载出来",
    ]

    @MainActor
    private static func fullRowButton(_ label: String, in app: XCUIApplication, rowY: CGFloat?) -> XCUIElement? {
        fullRowControl(label, in: app, rowY: rowY)?.element
    }

    @MainActor
    private static func fullRowControl(
        _ label: String, in app: XCUIApplication, rowY: CGFloat?
    ) -> (element: XCUIElement, frame: CGRect)? {
        let matches = app.buttons.matching(
            NSPredicate(format: "label == %@", argumentArray: [label])
        ).allElementsBoundByAccessibilityElement
        // Query AX hittability only after a single, nonempty frame matches
        // this row; a disappearing/off-row zoom-source node can otherwise
        // invalidate activation before the intended full-player node is read.
        let rowMatches = matches.compactMap { element -> (element: XCUIElement, frame: CGRect)? in
            let frame = element.frame
            guard frame.width > 0, frame.height > 0, frame.width.isFinite, frame.height.isFinite,
                  frame.midX.isFinite, frame.midY.isFinite,
                  rowY.map({ abs(frame.midY - $0) <= 18 }) ?? true else { return nil }
            return (element, frame)
        }
        guard rowMatches.count == 1, let control = rowMatches.first, app.state == .runningForeground else { return nil }
        let usableWindows = app.windows.allElementsBoundByAccessibilityElement.compactMap { window -> CGRect? in
            let frame = window.frame
            guard frame.width > 2, frame.height > 2, frame.width.isFinite, frame.height.isFinite,
                  frame.minX.isFinite, frame.minY.isFinite else { return nil }
            return frame.insetBy(dx: 1, dy: 1)
        }
        // Use the current app window for Back and the intended tap target,
        // not the screen or the hidden zoom source. Ambiguity fails closed.
        guard usableWindows.count == 1, usableWindows[0].contains(control.frame),
              control.element.isEnabled, control.element.isHittable else { return nil }
        return control
    }

    @MainActor
    private static func pausedDockedTitle(_ title: String, in app: XCUIApplication, by tab: XCUIElement) -> XCUIElement? {
        // A Library card with the same title is not the mini-player.
        // The real tab accessory is just over (or inline with) the tabs
        // and has its own Play control to the right of the title.
        let tabFrame = tab.frame
        guard tabFrame.width >= 20, tabFrame.height >= 20 else { return nil }
        let labels = app.buttons.matching(
            NSPredicate(format: "label == %@", argumentArray: [title])
        ).allElementsBoundByAccessibilityElement
        let matches = labels.filter { element in
            guard element.isHittable else { return false }
            let frame = element.frame
            guard frame.width >= 36, (22...76).contains(frame.height),
                  frame.midY >= tabFrame.minY - 96, frame.midY <= tabFrame.maxY + 8,
                  let play = fullRowButton("播放", in: app, rowY: frame.midY) else { return false }
            let transport = play.frame
            return transport.midX > frame.maxX - 8 && transport.minX < frame.maxX + 40
                && fullRowButton("暂停", in: app, rowY: frame.midY) == nil
        }
        return matches.count == 1 ? matches[0] : nil
    }

    @MainActor
    private static func clockAdvances(_ clock: XCUIElement, in app: XCUIApplication, within timeout: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var first: Int?
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard app.state == .runningForeground else { return false }
            if let second = heardSecond(clock) {
                if let first, second >= first + 2 {
                    return app.state == .runningForeground && ProcessInfo.processInfo.systemUptime <= deadline
                }
                if first == nil { first = second }
            }
            // The just-mounted clock can be missing its duration briefly.
            // Finding its first valid sample never renews the same budget.
            let left = deadline - ProcessInfo.processInfo.systemUptime
            if left > 0 { Thread.sleep(forTimeInterval: min(0.15, left)) }
        }
        return false
    }

    @MainActor
    private static func playerRouteReceipt(
        _ app: XCUIApplication, collapse: XCUIElement, title: XCUIElement,
        clock: XCUIElement, failure: XCUIElement, rowY: CGFloat?
    ) -> String {
        // Each probe is evaluated independently, unlike a short-circuit
        // assertion. The receipt contains only fixed names and state.
        let library = app.navigationBars["资料库"].exists
        let cover = collapse.exists
        let titleFound = title.exists
        let clockFound = clock.exists
        let pauseFound = fullRowButton("暂停", in: app, rowY: rowY) != nil
        let playFound = fullRowButton("播放", in: app, rowY: rowY) != nil
        let forwardFound = fullRowButton("前进 10 秒", in: app, rowY: rowY) != nil
        let backFound = fullRowButton("后退 10 秒", in: app, rowY: rowY) != nil
        let alert = app.alerts.firstMatch.exists
        let knownFailure = failure.exists
        return "library=\(library), cover=\(cover), title=\(titleFound), clock=\(clockFound), "
            + "pauseHit=\(pauseFound), playHit=\(playFound), forwardHit=\(forwardFound), backHit=\(backFound), "
            + "alert=\(alert), knownFailure=\(knownFailure)."
    }

    @MainActor
    private static func heardSecond(_ element: XCUIElement) -> Int? {
        guard element.exists, let value = element.value as? String,
              value.hasPrefix("已播放 "), value.hasSuffix(" 秒，共 36 秒") else { return nil }
        let seconds = Int(value.dropFirst("已播放 ".count).dropLast(" 秒，共 36 秒".count))
        guard let seconds, (0...36).contains(seconds) else { return nil }
        return seconds
    }

    @MainActor
    private static func staysPaused(clock: XCUIElement, playVisible: () -> Bool, near target: Int) -> Bool {
        guard playVisible(), let first = heardSecond(clock), abs(first - target) <= 1 else { return false }
        var minimum = min(target, first), maximum = max(target, first)
        // Start after a real sample. A single AX lookup may itself take
        // longer than the dwell on a slow hosted machine.
        let began = ProcessInfo.processInfo.systemUptime
        repeat {
            Thread.sleep(forTimeInterval: 0.18)
            guard playVisible(), let sample = heardSecond(clock) else { return false }
            minimum = min(minimum, sample)
            maximum = max(maximum, sample)
            if maximum - minimum > 1 { return false }
            if ProcessInfo.processInfo.systemUptime - began >= 2.2 { return true }
        } while true
    }

    @MainActor
    private static func eventually(for timeout: TimeInterval, _ predicate: () -> Bool) -> Bool {
        let until = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            if predicate() { return true }
            Thread.sleep(forTimeInterval: 0.15)
        } while ProcessInfo.processInfo.systemUptime < until
        return false
    }

    @MainActor
    private static func barBand(_ expected: [Int], near prior: Int? = nil) -> Int? {
        // Never attach or write pixels. Check three spatially ordered, bright
        // flat color bars across a band in the picture, not an app-wide tint.
        let png = XCUIScreen.main.screenshot().pngRepresentation
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width < image.height,
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = 160, height = 256, stride = width * 4
        let blocks = [[0.22, 0.30], [0.46, 0.54], [0.70, 0.78]]
        var rgba = [UInt8](repeating: 0, count: stride * height)
        return rgba.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Int? in
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: stride,
                                          space: sRGB, bitmapInfo: info) else { return nil }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            var consecutive = 0
            for y in (height / 5)..<(height * 4 / 5) {
                let matches = blocks.indices.allSatisfy { block in
                    let c = expected[block]
                    return blocks[block].allSatisfy { fraction in
                        let p = y * stride + Int(fraction * Double(width)) * 4
                        let channel = Int(bytes[p + c])
                        let others = max(Int(bytes[p + (c + 1) % 3]), Int(bytes[p + (c + 2) % 3]))
                        return bytes[p + 3] >= 240 && channel >= 150 && channel - others >= 100
                    }
                }
                consecutive = matches ? consecutive + 1 : 0
                if consecutive >= 11, prior.map({ abs(y - 5 - $0) <= 6 }) ?? true { return y - 5 }
            }
            return nil
        }
    }
}
