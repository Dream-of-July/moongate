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
        let pause = app.buttons["暂停"], play = app.buttons["播放"]
        let forward = app.buttons["前进 10 秒"], back = app.buttons["后退 10 秒"]
        let clock = app.descendants(matching: .any).matching(identifier: "播放进度").firstMatch
        let spinner = app.descendants(matching: .any).matching(identifier: "正在加载").firstMatch
        let failure = app.staticTexts.matching(NSPredicate(
            format: "label IN %@", argumentArray: [Self.stockPlayerErrors]
        )).firstMatch
        guard collapse.wait(for: \.isHittable, toEqual: true, timeout: 6),
              title.waitForExistence(timeout: 3) else {
            XCTFail("Stock player cover not proven. " + Self.playerRouteReceipt(
                app, collapse: collapse, title: title, pause: pause, play: play, clock: clock, failure: failure))
            return
        }
        print("MOONGATE-XCUI: real player cover and seeded title witnessed.")

        var initial: String?
        var playVisibleSince: TimeInterval?
        let toggles = app.buttons.matching(NSPredicate(
            format: "label IN %@", argumentArray: [["暂停", "播放"]]
        ))
        guard Self.eventually(for: 8, {
            guard !failure.exists else { return false }
            let visible = toggles.allElementsBoundByIndex.filter(\.isHittable)
            guard visible.count == 1, let button = visible.first else {
                playVisibleSince = nil
                return false
            }
            if button.label == "暂停" {
                initial = "autoplay"
                return true
            }
            guard button.label == "播放", !spinner.exists else {
                playVisibleSince = nil
                return false
            }
            let now = ProcessInfo.processInfo.systemUptime
            if playVisibleSince == nil { playVisibleSince = now }
            guard now - (playVisibleSince ?? now) >= 0.8 else { return false }
            initial = "manual"
            return true
        }) else {
            XCTFail("Stock player has no usable initial transport. " + Self.playerRouteReceipt(
                app, collapse: collapse, title: title, pause: pause, play: play, clock: clock, failure: failure))
            return
        }
        if initial == "manual" {
            // The normal card currently requests autoplay. A stable visible
            // Play control exercises manual playback but does not verify that
            // the card's autoplay worked. Never use Retry to mask a real error.
            guard !failure.exists, play.isHittable else {
                XCTFail("The stock Play affordance changed before the manual tap.")
                return
            }
            play.tap()
            print("MOONGATE-XCUI: manual Play tapped; stock card autoplay not demonstrated.")
            XCTAssertTrue(pause.wait(for: \.isHittable, toEqual: true, timeout: 8),
                          "Visible manual Play did not reach the stock Pause affordance.")
        }
        XCTAssertFalse(failure.exists)
        XCTAssertTrue(pause.isHittable && forward.isHittable && back.isHittable && clock.exists)

        let first = try XCTUnwrap(Self.heardSecond(clock))
        guard Self.eventually(for: 6, {
            guard let seconds = Self.heardSecond(clock) else { return false }
            return seconds >= first + 2 && seconds <= 8
        }) else {
            XCTFail("The actual player timeline did not advance in the first color phase.")
            return
        }
        if initial == "autoplay" {
            print("MOONGATE-XCUI: stock card autoplay and an advancing real clock demonstrated.")
        } else {
            print("MOONGATE-XCUI: an advancing real clock demonstrated after manual Play (not autoplay).")
        }

        pause.tap()
        XCTAssertTrue(play.wait(for: \.isHittable, toEqual: true, timeout: 6))
        let held = try XCTUnwrap(Self.heardSecond(clock))
        XCTAssertTrue((2...9).contains(held), "The reference clock must stay away from the first palette cut.")
        XCTAssertTrue(Self.staysPaused(clock: clock, play: play, near: held),
                      "At least 2.2 seconds of sampled clock readings while Play is enabled must stay within one integer second.")
        var firstBand: Int?
        XCTAssertTrue(Self.eventually(for: 5) {
            guard play.isHittable, let observed = Self.heardSecond(clock), abs(observed - held) <= 1 else { return false }
            firstBand = Self.barBand([0, 1, 2])
            return firstBand != nil
        }, "Expected rendered red-green-blue video bars while paused, not a black layer or static controls.")
        let pictureBand = try XCTUnwrap(firstBand)

        var seekFrom = try XCTUnwrap(Self.heardSecond(clock))
        // Each press has a separate native decoded phase. An optimistic
        // clock change cannot stand in for either actual seek.
        for (index, colors) in [[2, 0, 1], [1, 2, 0]].enumerated() {
            XCTAssertTrue(forward.isHittable && play.isHittable)
            forward.tap()
            let start = seekFrom
            let expected = (start + 8)...(start + 12)
            XCTAssertTrue(Self.eventually(for: 7) {
                guard play.isHittable, let seconds = Self.heardSecond(clock), expected.contains(seconds) else { return false }
                return Self.barBand(colors, near: pictureBand) != nil
            }, "Forward press \(index + 1) never presented its own decoded palette near the ten-second target.")
            seekFrom = try XCTUnwrap(Self.heardSecond(clock))
            XCTAssertTrue(expected.contains(seekFrom))
            XCTAssertTrue(Self.staysPaused(clock: clock, play: play, near: seekFrom),
                          "Forward press \(index + 1) moved out of its paused rendered phase.")
        }
        XCTAssertGreaterThanOrEqual(seekFrom, 19)

        play.tap()
        XCTAssertTrue(pause.wait(for: \.isHittable, toEqual: true, timeout: 5))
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
    private static func playerRouteReceipt(
        _ app: XCUIApplication, collapse: XCUIElement, title: XCUIElement,
        pause: XCUIElement, play: XCUIElement, clock: XCUIElement, failure: XCUIElement
    ) -> String {
        // Only this synthetic flow's fixed probes are allowed in public CI
        // output. Never dump a hierarchy, attach an image, or print raw views.
        let library = app.navigationBars["资料库"]
        let playerButton = collapse.exists && collapse.isHittable
        let pauseButton = pause.exists && pause.isHittable
        let playButton = play.exists && play.isHittable
        let kinds = ["offline", "slow", "unsupported", "load-failed"]
        let failureKind = failure.exists
            ? stockPlayerErrors.firstIndex(of: failure.label).map { kinds[$0] } ?? "unclassified"
            : "none"
        return "library=\(library.exists && library.isHittable), "
            + "collapse=\(collapse.exists)/\(playerButton), title=\(title.exists), "
            + "pause=\(pause.exists)/\(pauseButton), play=\(play.exists)/\(playButton), "
            + "clock=\(clock.exists), alert=\(app.alerts.firstMatch.exists), knownFailure=\(failureKind)."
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
    private static func staysPaused(clock: XCUIElement, play: XCUIElement, near target: Int) -> Bool {
        let began = ProcessInfo.processInfo.systemUptime
        var minimum = target, maximum = target
        repeat {
            guard play.isHittable, let sample = heardSecond(clock) else { return false }
            minimum = min(minimum, sample)
            maximum = max(maximum, sample)
            if maximum - minimum > 1 { return false }
            if ProcessInfo.processInfo.systemUptime - began >= 2.2 { return true }
            Thread.sleep(forTimeInterval: 0.18)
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
