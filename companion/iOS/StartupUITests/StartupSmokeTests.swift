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

    /// A neutral kept clip with no pairing, credential or saved summary.
    @MainActor
    func testKeptClipPortraitMoreShowsSummaryWithoutOfferingGeneration() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        let card = try openNeutralSummaryLibrary(in: app)
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()

        try openPortraitSummaryMenu(in: app)
        XCTAssertTrue(app.staticTexts["暂无可读的总结"].waitForExistence(timeout: 8))
        assertNoSummaryGeneration(in: app)
        attachSummaryScreenshot("Portrait player - no saved archive", in: app)
    }

    /// A neutral complete track and its saved phone archive; no paired Mac.
    @MainActor
    func testKeptClipPortraitMoreReadsSavedSummary() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        let card = try openNeutralSummaryLibrary(in: app)
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()

        try openPortraitSummaryMenu(in: app)
        XCTAssertTrue(app.staticTexts["B4 neutral archive overview"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["B4 neutral archive chapter"].exists)
        XCTAssertTrue(app.staticTexts["仅供参考 · 未核实与当前视频对应"].exists)
        XCTAssertFalse(app.staticTexts["暂无可读的总结"].exists)
        XCTAssertFalse(app.buttons["存储总结"].exists)
        XCTAssertFalse(app.buttons["跳到字幕"].exists)
        XCTAssertFalse(app.staticTexts["字幕 1 · 0:00.000"].exists)
        XCTAssertFalse(app.staticTexts["讲者原意"].exists, "Unbound archive prose is not attributed as a proven quote.")
        XCTAssertFalse(app.buttons["2:03"].exists)
        XCTAssertFalse(app.staticTexts["2:03"].exists, "An unbound archive does not lend its clock to the current file.")
        assertNoSummaryGeneration(in: app)
        attachSummaryScreenshot("Portrait player - saved archive", in: app)
    }

    /// Info retains just its existing secondary More action, never the old
    /// large standalone button next to the playback affordance.
    @MainActor
    func testKeptClipInfoKeepsSummaryOnlyInItsMoreMenu() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        let card = try openNeutralSummaryLibrary(in: app)
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).press(forDuration: 1)
        let info = app.buttons["信息"]
        XCTAssertTrue(info.wait(for: \.isHittable, toEqual: true, timeout: 6))
        info.tap()
        let play = app.buttons["播放"]
        XCTAssertTrue(play.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertFalse(app.buttons["item.info.summary"].exists)
        XCTAssertFalse(app.buttons["AI 总结"].exists)
        attachSummaryScreenshot("Video Info - no primary Summary button", in: app)
        let playFrame = play.frame
        let more = app.buttons.matching(NSPredicate(format: "label == %@", "更多"))
            .allElementsBoundByAccessibilityElement.filter {
                $0.frame.minX >= playFrame.maxX && abs($0.frame.midY - playFrame.midY) <= 12
            }
        XCTAssertEqual(more.count, 1, "Find the actual secondary control on the Info playback row.")
        let entry = try XCTUnwrap(more.first)
        XCTAssertTrue(entry.isHittable)
        entry.tap()
        try openSingleSummaryMenuAction(in: app)
        XCTAssertTrue(app.staticTexts["暂无可读的总结"].waitForExistence(timeout: 8))
        assertNoSummaryGeneration(in: app)
    }

    @MainActor
    private func openNeutralSummaryLibrary(in app: XCUIApplication) throws -> XCUIElement {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Dedicated, owned Simulator required")
        #else
        guard ProcessInfo.processInfo.environment["MOONGATE_NATIVE_SUMMARY_OVERFLOW_QA"] == "1" else {
            throw XCTSkip("Requires an owned Simulator with the matching neutral summary fixture")
        }
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        app.launchEnvironment = [:]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        let library = app.tabBars.buttons["资料库"]
        XCTAssertTrue(library.wait(for: \.isHittable, toEqual: true, timeout: 12))
        library.tap()
        XCTAssertTrue(library.wait(for: \.isSelected, toEqual: true, timeout: 8))
        let card = app.buttons["Moongate CI Local Clip"]
        XCTAssertTrue(card.wait(for: \.isHittable, toEqual: true, timeout: 10))
        return card
        #endif
    }

    @MainActor
    private func openPortraitSummaryMenu(in app: XCUIApplication) throws {
        let collapse = app.buttons["收起"].firstMatch
        XCTAssertTrue(collapse.wait(for: \.isHittable, toEqual: true, timeout: 6),
                      "The native full player did not mount.")
        let playerWindow = app.windows.firstMatch
        var previousFrame: CGRect?
        var portraitFrame: CGRect?
        XCTAssertTrue(Self.eventually(for: 6) {
            guard app.state == .runningForeground, XCUIDevice.shared.orientation == .portrait,
                  app.windows.count == 1, playerWindow.exists, collapse.isHittable else { return false }
            let f = playerWindow.frame
            guard f.width > 1, f.height > f.width, f.width.isFinite, f.height.isFinite else { return false }
            defer { previousFrame = f }
            guard f == previousFrame, f.contains(collapse.frame) else { return false }
            portraitFrame = f
            return true
        }, "No stable upright viewport with the actual full player mounted.")
        let bounds = try XCTUnwrap(portraitFrame)
        XCTAssertFalse(app.buttons["AI 总结"].exists, "AI 总结 must not be a large direct player action.")

        // The normal menu can stay open while XCUITest waits for the app to
        // idle. End-of-video then closes this short kept fixture before any
        // menu row is queried. Pause through the real full-player control.
        func isFullPlayerTransport(_ element: XCUIElement) -> Bool {
            guard element.exists, element.isEnabled, element.isHittable else { return false }
            let frame = element.frame
            return bounds.contains(frame) && frame.minY > collapse.frame.maxY
                && abs(frame.midX - bounds.midX) < 24 && frame.width >= 40 && frame.height >= 40
        }
        var pause: XCUIElement?
        XCTAssertTrue(Self.eventually(for: 6) {
            let visible = playerWindow.buttons.matching(NSPredicate(format: "label == %@", "暂停"))
                .allElementsBoundByAccessibilityElement.filter(isFullPlayerTransport)
            guard visible.count == 1 else { return false }
            pause = visible.first
            return true
        }, "The active portrait player must expose one central Pause action.")
        try XCTUnwrap(pause).tap()
        XCTAssertTrue(Self.eventually(for: 6) {
            collapse.isHittable && playerWindow.buttons.matching(NSPredicate(format: "label == %@", "播放"))
                .allElementsBoundByAccessibilityElement.filter(isFullPlayerTransport).count == 1
        }, "Pause must keep this full player mounted with a central Play action.")

        let handleBottom = collapse.frame.maxY
        // More lives in the heading, outside the animated transport drawer.
        // Reading the transport clock or a Back snapshot here can choose an
        // AX node that vanishes during rest/wake and never opens this menu.
        let overflow = playerWindow.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "更多"))
        var more: XCUIElement?
        XCTAssertTrue(Self.eventually(for: 6) {
            guard app.state == .runningForeground, playerWindow.exists, playerWindow.frame == bounds else {
                return false
            }
            let buttons = overflow.allElementsBoundByIndex.filter {
                $0.elementType == .button || $0.elementType == .popUpButton
            }
            let visible = buttons.filter {
                guard $0.exists else { return false }
                let frame = $0.frame
                return frame.width >= 40 && frame.height >= 40 && frame.midX > bounds.midX
                    && frame.minY > handleBottom && bounds.contains(frame) && $0.isEnabled && $0.isHittable
            }
            guard visible.count == 1 else { return false }
            more = visible.first
            return true
        }, "No unique enabled More action in the portrait full-player heading.")
        try XCTUnwrap(more).tap()
        try openSingleSummaryMenuAction(in: app)
    }

    @MainActor
    private func openSingleSummaryMenuAction(in app: XCUIApplication) throws {
        var entry: XCUIElement?
        XCTAssertTrue(Self.eventually(for: 5) {
            let rows = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "AI 总结"))
                .allElementsBoundByAccessibilityElement
                .filter { $0.elementType == .button || $0.elementType == .menuItem }
            guard rows.count == 1, let row = rows.first, row.isEnabled, row.isHittable else { return false }
            entry = row
            return true
        }, "The stock overflow must offer exactly one enabled AI 总结 row.")
        attachSummaryScreenshot("One AI 总结 row in the existing overflow", in: app)
        try XCTUnwrap(entry).tap()
        XCTAssertTrue(app.navigationBars["AI 总结"].waitForExistence(timeout: 6))
    }

    @MainActor
    private func assertNoSummaryGeneration(in app: XCUIApplication) {
        for title in ["生成", "在本机生成", "在 Mac 上生成", "设置 API", "更换服务", "收藏片段"] {
            XCTAssertFalse(app.buttons[title].exists, "Unexpected menu/reader action: \(title)")
        }
    }

    @MainActor
    private func attachSummaryScreenshot(_ title: String, in app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = title
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// Run on a clean simulator with only the normal synthetic kept-video seed.
    // MARK: Reading along
    // Need the longer fixture: MakeKeptPlaybackFixture.swift <folder> transcript

    /// Controls that rest, wake, are pulled away by the handle and come back.
    @MainActor
    func testTranscriptControlsRestWakeAndPullAway() throws {
        let app = try openTranscriptClip()
        defer { app.terminate() }
        let scrubber = app.descendants(matching: .any)["播放进度"].firstMatch
        let expand = app.buttons["展开全文"], shrink = app.buttons["收起全文"]
        XCTAssertTrue(expand.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertGreaterThanOrEqual(expand.frame.height, 44)
        let placed = try XCTUnwrap(Self.settledLine(in: app))
        attachTranscriptScreenshot("1-controls")

        // They step aside by themselves and leave nothing to press.
        XCTAssertTrue(Self.eventually(for: 12) { !scrubber.isHittable && !expand.isHittable }, "The controls never rested.")
        for name in ["暂停", "前进 10 秒", "字幕稿", "字幕稿设置", "播放到", "展开全文", "收起全文"] {
            XCTAssertFalse(Self.onPage(app.buttons[name].firstMatch, in: app), "\(name) is still there while the controls rest.")
        }
        XCTAssertEqual(try XCTUnwrap(Self.settledLine(in: app)), placed, accuracy: 1, "The playing line moved with the controls.")
        attachTranscriptScreenshot("2-resting")

        // A touch where the transport was only wakes them.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
        XCTAssertTrue(scrubber.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertEqual(try XCTUnwrap(Self.settledLine(in: app)), placed, accuracy: 1)

        // The whole transcript, from the button.
        expand.tap()
        XCTAssertTrue(shrink.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertFalse(scrubber.isHittable)
        XCTAssertEqual(try XCTUnwrap(Self.settledLine(in: app)), placed, accuracy: 1)
        attachTranscriptScreenshot("3-reading")
        let before = try XCTUnwrap(Self.playingLine(in: app))
        XCTAssertTrue(Self.eventually(for: 8) { (Self.playingLine(in: app) ?? 0) > before }, "Playback stopped while reading.")
        shrink.tap()
        XCTAssertTrue(scrubber.wait(for: \.isHittable, toEqual: true, timeout: 4))

        // And by pulling: a short one goes back, a long one stays down.
        pull(expand, by: 40)
        XCTAssertTrue(Self.eventually(for: 3) { scrubber.isHittable && expand.isHittable })
        let menu = app.buttons["字幕稿设置"]
        XCTAssertTrue(menu.isHittable, "The menu stopped taking touches after an abandoned pull.")
        menu.tap()
        XCTAssertTrue(app.buttons["关闭全部字幕"].waitForExistence(timeout: 4))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.3)).tap()
        XCTAssertTrue(expand.wait(for: \.isHittable, toEqual: true, timeout: 4))
        pull(expand, by: 220)
        XCTAssertTrue(shrink.wait(for: \.isHittable, toEqual: true, timeout: 4), "Pulling did not open the whole transcript.")
        XCTAssertTrue(app.buttons["收起"].exists, "The pull closed the player instead.")
        pull(shrink, by: -160)
        XCTAssertTrue(scrubber.wait(for: \.isHittable, toEqual: true, timeout: 4))

        // Between the buttons there is no hidden line to press or to scroll.
        let row = try XCTUnwrap(Self.settledLine(in: app))
        let transport = app.buttons["后退 10 秒"].firstMatch.frame
        let gap = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: transport.minX - 14, dy: transport.midY))
        let playing = try XCTUnwrap(Self.playingLine(in: app))
        gap.tap()
        gap.press(forDuration: 0.05, thenDragTo: gap.withOffset(CGVector(dx: 0, dy: -120)))
        XCTAssertFalse(app.buttons["回到当前句"].exists, "The controls let a drag through to the transcript.")
        XCTAssertEqual(try XCTUnwrap(Self.settledLine(in: app)), row, accuracy: 1)
        XCTAssertLessThan(abs(try XCTUnwrap(Self.playingLine(in: app)) - playing), 8, "The controls let a tap through to a line.")
    }

    /// 回到当前句, asked for and by itself.
    @MainActor
    func testTranscriptReturnsToThePlayingLine() throws {
        let app = try openTranscriptClip()
        defer { app.terminate() }
        let back = app.buttons["回到当前句"], shrink = app.buttons["收起全文"]
        let placed = try XCTUnwrap(Self.settledLine(in: app))
        app.buttons["展开全文"].tap()
        XCTAssertTrue(shrink.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertFalse(back.exists, "Offered with the playing line in sight.")

        // Asked for, from both sides, with playback going on.
        for (index, up) in [true, true, false].enumerated() {
            browse(app, up: up, times: up ? 3 : 2)
            guard back.waitForExistence(timeout: 3) else {
                // At the top there may be nothing above to go to.
                XCTAssertFalse(up, "Not offered with the playing line out of sight.")
                continue
            }
            XCTAssertTrue(shrink.exists, "Browsing left the whole transcript.")
            attachTranscriptScreenshot("4-browsing-\(index)")
            back.tap()
            XCTAssertTrue(back.waitForNonExistence(timeout: 2))
            Thread.sleep(forTimeInterval: 0.7)
            XCTAssertEqual(try XCTUnwrap(Self.settledLine(in: app)), placed, accuracy: 1, "Return \(index) did not land.")
        }
        attachTranscriptScreenshot("5-returned")

        // By itself once idle, without leaving the whole transcript.
        browse(app, up: true, times: 3)
        XCTAssertTrue(back.waitForExistence(timeout: 3))
        let line = try XCTUnwrap(Self.playingLine(in: app) ?? 0)
        XCTAssertTrue(back.waitForNonExistence(timeout: 14), "Never went back by itself.")
        Thread.sleep(forTimeInterval: 0.7)
        XCTAssertEqual(try XCTUnwrap(Self.settledLine(in: app)), placed, accuracy: 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(Self.playingLine(in: app)), line)
        XCTAssertTrue(shrink.isHittable)

        // Paused it waits to be asked.
        shrink.tap()
        let pause = app.buttons["暂停"].firstMatch
        XCTAssertTrue(pause.wait(for: \.isHittable, toEqual: true, timeout: 4))
        pause.tap()
        XCTAssertTrue(app.buttons["播放"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 4))
        // Not on a long line, which sits higher than the measure used here.
        if try XCTUnwrap(Self.playingLine(in: app)) % 6 == 5 { app.buttons["后退 10 秒"].firstMatch.tap() }
        browse(app, up: true, times: 3)
        XCTAssertTrue(back.waitForExistence(timeout: 3))
        XCTAssertFalse(back.waitForNonExistence(timeout: 10), "Went back by itself while paused.")
        attachTranscriptScreenshot("6-paused-browsing")
        back.tap()
        Thread.sleep(forTimeInterval: 0.9)
        XCTAssertEqual(try XCTUnwrap(Self.settledLine(in: app)), placed, accuracy: 1)
    }

    @MainActor
    private func openTranscriptClip() throws -> XCUIApplication {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Dedicated, owned Simulator required")
        #else
        guard ProcessInfo.processInfo.environment["MOONGATE_TRANSCRIPT_QA"] == "1" else {
            throw XCTSkip("Requires an owned Simulator with the transcript fixture")
        }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = []
        app.launchEnvironment = [:]
        app.launch()
        let library = app.tabBars.buttons["资料库"]
        XCTAssertTrue(library.wait(for: \.isHittable, toEqual: true, timeout: 12))
        library.tap()
        let card = app.buttons["Moongate CI Local Clip"]
        XCTAssertTrue(card.wait(for: \.isHittable, toEqual: true, timeout: 10))
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.25)).tap()
        XCTAssertTrue(app.buttons["收起"].wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(Self.eventually(for: 8) { Self.playingLine(in: app) != nil }, "No playing line in the transcript.")
        return app
        #endif
    }

    @MainActor
    private func attachTranscriptScreenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func browse(_ app: XCUIApplication, up: Bool, times: Int) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.58 : 0.46))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.44 : 0.58))
        for _ in 0..<times { from.press(forDuration: 0.02, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0) }
    }

    @MainActor
    private func pull(_ handle: XCUIElement, by distance: CGFloat) {
        let from = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        // Held at the end, so distance alone decides, not a flick.
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: distance)),
                   withVelocity: .default, thenHoldForDuration: 0.3)
    }

    @MainActor
    private static func onPage(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        element.exists && element.isHittable
    }

    /// Number of the line marked as playing, from the fixture's text.
    @MainActor
    private static func playingLine(in app: XCUIApplication) -> Int? {
        playingRow(in: app)?.number
    }

    @MainActor
    private static func playingRow(in app: XCUIApplication) -> (number: Int, frame: CGRect)? {
        // One snapshot, so the text and the frame are of the same moment.
        guard let root = try? app.snapshot() else { return nil }
        var open: [any XCUIElementSnapshot] = [root]
        while let next = open.popLast() {
            if next.isSelected, next.label.hasPrefix("第 "), let number = Int(next.label.dropFirst(2).prefix { $0.isNumber }) {
                return (number, next.frame)
            }
            open += next.children
        }
        return nil
    }

    /// Top of the playing line once two looks agree. Follow puts every line
    /// at the same height, whichever plays, but the long ones: those move
    /// up until they fit above the controls.
    @MainActor
    private static func settledLine(in app: XCUIApplication) -> CGFloat? {
        var last: CGFloat?
        for _ in 0..<20 {
            let row = playingRow(in: app)
            let now = row.flatMap { $0.number % 6 == 5 ? nil : $0.frame.minY }
            if let now, let last, abs(now - last) < 0.5 { return now }
            last = now
            Thread.sleep(forTimeInterval: 0.2)
        }
        return nil
    }

    @MainActor
    func testSearchScopeHintStaysInEmptySearchWithoutCoveringSuggestions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = []
        app.launchEnvironment = [:]
        app.launch()
        defer { app.terminate() }

        let library = app.tabBars.buttons["资料库"]
        XCTAssertTrue(library.wait(for: \.isHittable, toEqual: true, timeout: 12))
        library.tap()
        XCTAssertTrue(library.wait(for: \.isSelected, toEqual: true, timeout: 8))
        let hint = app.staticTexts["search.scope.hint"]
        XCTAssertFalse(hint.isHittable, "The guide must not leak onto the passive Library tab.")
        let fixtureRow = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@", argumentArray: ["Moongate CI Local Clip"]
        )).firstMatch
        XCTAssertTrue(fixtureRow.wait(for: \.isHittable, toEqual: true, timeout: 8), "The synthetic kept-video seed is required.")

        func retainScreenshot(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        let search = app.tabBars.buttons.matching(NSPredicate(
            format: "label IN %@", argumentArray: [["搜索", "Search"]]
        )).firstMatch
        XCTAssertTrue(search.wait(for: \.isHittable, toEqual: true, timeout: 8))
        search.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 8))
        field.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
        let hintVisible = hint.wait(for: \.isHittable, toEqual: true, timeout: 8)
        let recent = app.staticTexts["最近添加"].firstMatch
        let recentVisible = recent.wait(for: \.isHittable, toEqual: true, timeout: 8)
        retainScreenshot("Search - empty and focused before typing")
        XCTAssertTrue(hintVisible)
        XCTAssertEqual(hint.label, "可搜标题、来源或标签")
        XCTAssertTrue(recentVisible)
        XCTAssertTrue(fixtureRow.wait(for: \.isHittable, toEqual: true, timeout: 8))
        let emptyFieldFrame = field.frame
        XCTAssertFalse(hint.frame.intersects(emptyFieldFrame), "The new copy must not overlap the search field.")
        XCTAssertLessThanOrEqual(hint.frame.maxY, recent.frame.minY + 1, "The hint must sit above the Recent heading.")
        XCTAssertLessThanOrEqual(recent.frame.maxY, keyboard.frame.minY + 1, "The heading must stay above the active keyboard.")
        XCTAssertLessThanOrEqual(fixtureRow.frame.maxY, keyboard.frame.minY + 1, "The first recent video should remain fully visible at default text size.")

        let query = "Moongate"
        field.typeText(" " + query)
        XCTAssertTrue(hint.waitForNonExistence(timeout: 8), "Typing must remove the hint, not leave it over results.")
        XCTAssertTrue(recent.waitForNonExistence(timeout: 8), "Typed search must leave the suggestions state.")
        XCTAssertTrue(fixtureRow.wait(for: \.isHittable, toEqual: true, timeout: 8), "The seeded title should match.")
        XCTAssertTrue(keyboard.exists, "Typing must retain native search focus.")
        XCTAssertEqual(field.frame.midY, emptyFieldFrame.midY, accuracy: 2, "The field must not jump when the hint disappears.")

        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: query.count))
        XCTAssertTrue(Self.eventually(for: 5) { (field.value as? String) == " " },
                      "Verify the space is still in the real input before checking the normalized query.")
        XCTAssertTrue(hint.wait(for: \.isHittable, toEqual: true, timeout: 8),
                      "Whitespace-only search must restore the hint and suggestions.")
        XCTAssertTrue(recent.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(keyboard.exists, "The same keyboard should stay focused during the return to suggestions.")

        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(Self.eventually(for: 5) {
            guard let value = field.value as? String else { return field.value == nil }
            return value.isEmpty || value == field.placeholderValue
        }, "The second deletion must clear the last space in the input.")
        XCTAssertTrue(hint.isHittable)
        XCTAssertTrue(keyboard.exists)
        retainScreenshot("Search - empty and focused after clearing")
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
            let shift = CGFloat(Double(5 - held) / Double(Self.clipSeconds))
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
        guard Self.tapUprightCollapse(in: app) else { return }
        guard collapse.waitForNonExistence(timeout: 6) else {
            // A remaining AX node is not enough to tell whether the cover
            // still owns input. Report only fixed surfaces, never the AX tree.
            let playerClock = clock.exists
            let libraryHit = library.isHittable
            XCTFail("收起 did not dismiss the full player. collapseAX=true, clockAX=\(playerClock), libraryHit=\(libraryHit).")
            return
        }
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
            return seconds >= seekFrom + 2 && seconds < Self.clipSeconds
        }, "Playing again did not advance from the new position.")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// Separately selectable on a new, normally seeded simulator.
    /// This case doesn't exercise the mini-player or depend on any other case.
    @MainActor
    func testSavedLocalClipSurvivesNativeFullscreenRoundTrip() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = []
        app.launchEnvironment = [:]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let library = app.tabBars.buttons["资料库"]
        XCTAssertTrue(library.wait(for: \.isHittable, toEqual: true, timeout: 12))
        XCTAssertFalse(app.staticTexts["欢迎使用月之门"].isHittable, "The normal kept clip seed is required.")
        library.tap()
        XCTAssertTrue(library.wait(for: \.isSelected, toEqual: true, timeout: 8))
        XCTAssertTrue(app.navigationBars["资料库"].waitForExistence(timeout: 8))
        let card = app.buttons["Moongate CI Local Clip"]
        XCTAssertTrue(card.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(card.frame.width >= 60 && card.frame.height >= 60)
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.25)).tap()

        let failure = app.staticTexts.matching(NSPredicate(
            format: "label IN %@", argumentArray: [Self.stockPlayerErrors]
        )).firstMatch
        func read(
            _ sideways: Bool, paused: Bool? = nil, afterPortraitReturn: Bool = false,
            report: ((RotationCheckpoint) -> Void)? = nil
        ) -> RotationReading? {
            guard !failure.exists, let reading = Self.rotationReading(in: app, sideways: sideways,
                                                                       afterPortraitReturn: afterPortraitReturn, report: report),
                  paused.map({ reading.paused == $0 }) ?? true else { return nil }
            return reading
        }
        var first: RotationReading?
        XCTAssertTrue(Self.eventually(for: 6) {
            first = read(false)
            return first != nil
        }, "No stable portrait viewport and enabled full-player transport after opening the seeded clip.")
        let opened = try XCTUnwrap(first)
        if !opened.paused { opened.transport.tap() }

        var baseline: RotationReading?
        XCTAssertTrue(Self.eventually(for: 6) {
            baseline = read(false, paused: true)
            return baseline != nil
        }, "No enabled Play on the actual paused portrait row.")
        let paused = try XCTUnwrap(baseline)
        // Reach phase three using the real relative scrub, not a test hook.
        if !(22...26).contains(paused.second) {
            let shift = CGFloat(Double(24 - paused.second) / Double(Self.clipSeconds))
            let startX: CGFloat = shift < 0 ? 0.94 : 0.12
            let endX = startX + shift
            XCTAssertTrue((0.05...0.95).contains(endX))
            let from = paused.clock.coordinate(withNormalizedOffset: CGVector(dx: startX, dy: 0.35))
            let to = paused.clock.coordinate(withNormalizedOffset: CGVector(dx: endX, dy: 0.35))
            from.press(forDuration: 0.12, thenDragTo: to)
        }
        var picture: Int?
        var position: Int?
        XCTAssertTrue(Self.eventually(for: 6) {
            guard let sample = read(false, paused: true), (22...26).contains(sample.second),
                  let frameBand = Self.barBand([1, 2, 0]) else { return false }
            picture = frameBand
            position = sample.second
            return true
        }, "The paused decoded rotation baseline was not established.")
        let band = try XCTUnwrap(picture)
        let held = try XCTUnwrap(position)
        XCTAssertTrue(Self.rotationRemainsPaused(near: held) { read(false, paused: true) })

        // Both commands belong to the actual player menus. Never change the
        // simulated device orientation or the app's orientation state here.
        try Self.chooseRotation("全屏", in: app, sideways: false)
        XCTAssertTrue(Self.eventually(for: 6) {
            read(true, paused: true).map { abs($0.second - held) <= 1 } ?? false
        }, "全屏 did not produce a landscape app viewport and stable full-player transport.")
        XCTAssertTrue(Self.rotationRemainsPaused(near: held) { read(true, paused: true) },
                      "The landscape player did not stay paused at the same clock.")
        try Self.chooseRotation("回到竖屏", in: app, sideways: true)

        func readReturned(paused: Bool, report: ((RotationCheckpoint) -> Void)? = nil) -> RotationReading? {
            read(false, paused: paused, afterPortraitReturn: true, report: report)
        }
        var sawViewport = false, sawRow = false, sawLiveClock = false, sawHeldClock = false, sawRaster = false
        let restored = Self.eventually(for: 6) {
            let sample = readReturned(paused: true) { checkpoint in
                switch checkpoint {
                case .viewport: sawViewport = true
                case .liveRow: sawRow = true
                case .clock: sawLiveClock = true
                }
            }
            guard let sample, abs(sample.second - held) <= 1 else { return false }
            sawHeldClock = true
            sawRaster = Self.barBand([1, 2, 0], near: band) != nil
            return sawRaster
        }
        XCTAssertTrue(restored, "回到竖屏 failed: portrait viewport=\(sawViewport), unique live stock row=\(sawRow), "
                      + "readable clock=\(sawLiveClock), retained clock=\(sawHeldClock), decoded portrait frame=\(sawRaster).")
        XCTAssertTrue(Self.rotationRemainsPaused(near: held) { readReturned(paused: true) })
        let returned = try XCTUnwrap(readReturned(paused: true))
        XCTAssertLessThanOrEqual(abs(returned.second - held), 1,
                                 "The final paused read no longer matched the retained position.")
        let tapBegan = ProcessInfo.processInfo.systemUptime
        returned.transport.tap()
        var runningBaseline: ResumeClockReading?
        XCTAssertTrue(Self.eventually(for: 5) {
            guard let sample = Self.resumedClock(in: app, from: returned),
                  sample.second + 2 < Self.clipSeconds,
                  Self.resumeClockAdvanced(from: returned.second, noEarlierThan: tapBegan, to: sample)
            else { return false }
            runningBaseline = sample
            return true
        }, "The first enabled Pause-state clock did not advance plausibly from the retained position.")
        let firstRunning = try XCTUnwrap(runningBaseline)
        XCTAssertTrue(Self.eventually(for: 5) {
            guard let sample = Self.resumedClock(in: app, from: returned),
                  sample.clockReadBegan >= firstRunning.clockReadEnded else { return false }
            return Self.resumeClockAdvanced(from: firstRunning.second, noEarlierThan: firstRunning.clockReadBegan, to: sample)
        }, "The second distinct enabled Pause-state clock did not advance plausibly again.")
        XCTAssertEqual(app.state, .runningForeground)
        print("MOONGATE-XCUI: stock fullscreen round trip held the clock, restored the decoded frame, and resumed.")
    }

    private static let stockPlayerErrors = [
        "连不上 Mac，视频没有加载出来", "连接太慢，视频没有加载出来",
        "这个视频暂时不能在手机上播放", "视频没有加载出来",
    ]

    @MainActor
    private static func tapUprightCollapse(in app: XCUIApplication) -> Bool {
        let windows = app.windows.allElementsBoundByAccessibilityElement.compactMap { window -> RotationViewport? in
            guard window.exists else { return nil }
            let frame = window.frame
            guard [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite),
                  frame.width > 2, frame.height > 2 else { return nil }
            return (window, frame)
        }
        guard app.state == .runningForeground, windows.count == 1, let owner = windows.first else {
            XCTFail("No unique foreground player viewport for 收起 (usable windows: \(windows.count)).")
            return false
        }
        let window = owner.window
        let viewport = owner.frame
        let labels = window.buttons.matching(
            NSPredicate(format: "label == %@", argumentArray: ["收起"])
        ).allElementsBoundByAccessibilityElement
        // Upright has a wide, centered handle above the picture. The glass
        // circle used sideways has the same label but is not this target.
        // Allow full-width endpoints at the window edge, unlike row buttons.
        let candidates: [RotationCandidate] = labels.map { ($0, $0.frame) }
        let handles = candidates.filter { Self.isUprightCollapseFrame($0.frame, in: viewport) }
        guard handles.count == 1, let target = handles.first else {
            var size = "unavailable"
            if candidates.count == 1, let frame = candidates.first?.frame,
               (0...4096).contains(frame.width), (0...4096).contains(frame.height) {
                size = "\(Int(frame.width.rounded()))x\(Int(frame.height.rounded()))pt"
            }
            XCTFail("No unique upright 收起 handle (labels: \(labels.count), qualified: \(handles.count), size: \(size)).")
            return false
        }
        guard target.element.isEnabled, target.element.isHittable, app.state == .runningForeground,
              window.exists, window.frame == viewport,
              Self.sameResumeFrame(target.element.frame, target.frame) else {
            XCTFail("The upright 收起 handle was not live at its measured frame.")
            return false
        }
        let x = (target.frame.midX - viewport.minX) / viewport.width
        let y = (target.frame.midY - viewport.minY) / viewport.height
        print("MOONGATE-XCUI: upright collapse tap per-mille x=\(Int((x * 1000).rounded())) y=\(Int((y * 1000).rounded())).")
        // One physical tap at the visible handle's center. No alternate swipe
        // or second press: the dock state below must prove this action.
        window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
        return true
    }

    private static func isUprightCollapseFrame(_ frame: CGRect, in viewport: CGRect) -> Bool {
        guard [frame.minX, frame.minY, frame.width, frame.height,
               viewport.minX, viewport.minY, viewport.width, viewport.height].allSatisfy(\.isFinite),
              viewport.height > viewport.width, viewport.width > 2,
              viewport.insetBy(dx: -1, dy: 0).contains(frame),
              (16...60).contains(frame.height), frame.width >= viewport.width * 0.65 else { return false }
        let x = (frame.midX - viewport.minX) / viewport.width
        let y = (frame.midY - viewport.minY) / viewport.height
        return (0.44...0.56).contains(x) && (0...0.18).contains(y)
    }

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

    private typealias RotationCandidate = (element: XCUIElement, frame: CGRect)
    private typealias RotationViewport = (window: XCUIElement, frame: CGRect)
    /// Long enough that a slow host still finds the controls before the clip
    /// ends and the player closes; under a minute, past which the clock is
    /// heard in whole minutes. Same as `duration` in
    /// `MakeKeptPlaybackFixture.swift`.
    private static let clipSeconds = 59

    private struct RotationReading {
        let viewport: RotationViewport
        let clock: XCUIElement
        let timeline: CGRect
        let second: Int
        let rowY: CGFloat
        let transport: XCUIElement
        let transportFrame: CGRect
        let paused: Bool
    }

    private struct ResumeClockReading {
        let second: Int
        let clockReadBegan: TimeInterval
        let clockReadEnded: TimeInterval
    }

    private struct RotationSurface {
        let viewport: RotationViewport
        let clock: RotationCandidate
        let back: RotationCandidate
        let toggle: RotationCandidate
    }

    private enum RotationCheckpoint { case viewport, liveRow, clock }

    @MainActor
    private static func rotationReading(
        in app: XCUIApplication, sideways: Bool, afterPortraitReturn: Bool = false,
        report: ((RotationCheckpoint) -> Void)? = nil
    ) -> RotationReading? {
        guard app.state == .runningForeground, !afterPortraitReturn || !sideways else { return nil }
        let viewports = app.windows.allElementsBoundByAccessibilityElement.compactMap { window -> RotationViewport? in
            guard window.exists else { return nil }
            let f = window.frame
            guard f.width > 2, f.height > 2, f.width.isFinite, f.height.isFinite,
                  f.minX.isFinite, f.minY.isFinite else { return nil }
            return (window, f)
        }
        // Only after the proven native Return action can UIKit leave a
        // second window behind. In that phase qualify the actual portrait
        // player owner by its own stock clock/Back/transport, not its index
        // or a global app query that could combine separate windows.
        guard afterPortraitReturn || viewports.count == 1 else { return nil }
        let oriented = viewports.filter { viewport in
            let f = viewport.frame
            return sideways ? f.width > f.height : f.height > f.width
        }
        guard !oriented.isEmpty else { return nil }
        report?(.viewport)
        let surfaces = oriented.compactMap { viewport -> RotationSurface? in
            let scope: XCUIElement = afterPortraitReturn ? viewport.window : app
            return rotationSurface(in: scope, viewport: viewport, sideways: sideways)
        }
        guard surfaces.count == 1, let surface = surfaces.first,
              let toggle = liveRotationElement([surface.toggle]),
              liveRotationElement([surface.clock]) != nil, liveRotationElement([surface.back]) != nil else { return nil }
        let label = toggle.label
        guard label == "播放" || label == "暂停" else { return nil }
        report?(.liveRow)
        guard let second = heardSecond(surface.clock.element), app.state == .runningForeground else { return nil }
        report?(.clock)
        return RotationReading(viewport: surface.viewport, clock: surface.clock.element,
                               timeline: surface.clock.frame, second: second, rowY: surface.back.frame.midY,
                               transport: toggle, transportFrame: surface.toggle.frame, paused: label == "播放")
    }

    @MainActor
    private static func resumedClock(in app: XCUIApplication, from held: RotationReading) -> ResumeClockReading? {
        // The last paused reading already proved the only visible portrait
        // player owner and exact full row. Bound identity, not a window index,
        // is reused; sample fresh controls in that window on both reads.
        let viewport = held.viewport
        let owner = viewport.window
        guard app.state == .runningForeground, owner.exists, owner.frame == viewport.frame else { return nil }
        let clocks = rotationCandidates(["播放进度"], from: owner.otherElements, in: viewport.frame)
        guard clocks.count == 1, let clock = clocks.first, sameResumeFrame(clock.frame, held.timeline) else { return nil }
        let clockReadBegan = ProcessInfo.processInfo.systemUptime
        guard let second = heardSecond(clock.element) else { return nil }
        let clockReadEnded = ProcessInfo.processInfo.systemUptime

        // Capture the actual clock before the transport hit-point lookups.
        // A reading still counts only when the same row has one live Pause.
        let toggles = rotationCandidates(["播放", "暂停"], from: owner.buttons, in: viewport.frame)
            .filter { abs($0.frame.midY - held.rowY) <= 18 }
        guard toggles.count == 1, let toggle = toggles.first, sameResumeFrame(toggle.frame, held.transportFrame),
              let pause = liveRotationElement(toggles), pause.label == "暂停",
              liveRotationElement(clocks) != nil, app.state == .runningForeground else { return nil }
        return ResumeClockReading(second: second, clockReadBegan: clockReadBegan, clockReadEnded: clockReadEnded)
    }

    private static func sameResumeFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1
            && abs(a.maxX - b.maxX) <= 1 && abs(a.maxY - b.maxY) <= 1
    }

    private static func resumeClockAdvanced(
        from prior: Int, noEarlierThan earliest: TimeInterval, to sample: ResumeClockReading
    ) -> Bool {
        guard sample.clockReadBegan >= earliest, sample.clockReadEnded >= sample.clockReadBegan,
              sample.second < clipSeconds else { return false }
        let elapsed = sample.clockReadEnded - earliest
        let advancement = sample.second - prior
        // The fixture plays at stock 1x. The clock rounds to whole seconds;
        // its integer difference cannot exceed ceil(live elapsed time).
        return elapsed.isFinite && advancement >= 2 && Double(advancement) <= elapsed.rounded(.up)
    }

    @MainActor
    private static func rotationSurface(
        in scope: XCUIElement, viewport: RotationViewport, sideways: Bool
    ) -> RotationSurface? {
        // Resolve fresh geometry for the exact visible clock and full Back.
        // SwiftUI remounts these while transitioning.
        let clocks = rotationCandidates(["播放进度"], from: scope.descendants(matching: .any), in: viewport.frame)
        let backs = rotationCandidates(["后退 10 秒"], from: scope.buttons, in: viewport.frame)
        guard clocks.count == 1, backs.count == 1, let clock = clocks.first, let back = backs.first else { return nil }
        let timeline = clock.frame
        let rowY = back.frame.midY
        guard timeline.width >= 100, (sideways ? timeline.midY > rowY + 16 : timeline.midY < rowY - 16) else { return nil }
        let toggles = rotationCandidates(["播放", "暂停"], from: scope.buttons, in: viewport.frame)
            .filter { abs($0.frame.midY - rowY) <= 18 }
        guard toggles.count == 1, let toggle = toggles.first else { return nil }
        return RotationSurface(viewport: viewport, clock: clock, back: back, toggle: toggle)
    }

    @MainActor
    private static func rotationCandidates(
        _ labels: [String], from query: XCUIElementQuery, in viewport: CGRect
    ) -> [RotationCandidate] {
        let visible = viewport.insetBy(dx: 1, dy: 1)
        return query.matching(NSPredicate(format: "label IN %@", argumentArray: [labels]))
            .allElementsBoundByAccessibilityElement.compactMap { element -> RotationCandidate? in
                let f = element.frame
                guard f.width > 0, f.height > 0, f.width.isFinite, f.height.isFinite,
                      f.minX.isFinite, f.minY.isFinite, visible.contains(f) else { return nil }
                return (element, f)
            }
    }

    @MainActor
    private static func liveRotationElement(_ candidates: [RotationCandidate]) -> XCUIElement? {
        // AX may throw on an offscreen or disappearing duplicate. Never
        // request a hit point before geometry, row and uniqueness agree.
        guard candidates.count == 1, let sole = candidates.first,
              sole.element.isEnabled, sole.element.isHittable else { return nil }
        return sole.element
    }

    @MainActor
    private static func rotationRemainsPaused(near target: Int, sample: () -> RotationReading?) -> Bool {
        guard let first = sample(), first.paused, abs(first.second - target) <= 1 else { return false }
        var low = min(target, first.second), high = max(target, first.second)
        // Demand distinct fresh observations at least 2.2 s apart; slow AX
        // calls or a stale clock/Play node do not establish paused playback.
        let began = ProcessInfo.processInfo.systemUptime
        repeat {
            Thread.sleep(forTimeInterval: 0.18)
            guard let latest = sample(), latest.paused else { return false }
            low = min(low, latest.second)
            high = max(high, latest.second)
            if high - low > 1 { return false }
            if ProcessInfo.processInfo.systemUptime - began >= 2.2 { return true }
        } while true
    }

    @MainActor
    private static func rotationMore(
        in app: XCUIApplication, sideways: Bool
    ) -> (element: XCUIElement, viewport: RotationViewport)? {
        guard let state = rotationReading(in: app, sideways: sideways), state.paused else { return nil }
        let timeline = state.timeline
        let closeFrame: CGRect?
        if sideways {
            let close = rotationCandidates(["收起"], from: app.buttons, in: state.viewport.frame)
            guard close.count == 1, let frame = close.first?.frame else { return nil }
            closeFrame = frame
        } else {
            // The upright handle is full width, not the landscape row anchor.
            closeFrame = nil
        }
        let controls = rotationCandidates(["更多"], from: app.buttons, in: state.viewport.frame).filter {
            let f = $0.frame
            guard f.midX > timeline.midX else { return false }
            if let closeFrame {
                return abs(f.midY - closeFrame.midY) <= 18 && closeFrame.midX < timeline.midX
                    && f.midY < state.rowY - 16
            }
            return f.midY < timeline.midY - 8 && f.midY >= timeline.midY - 136
        }
        guard let more = liveRotationElement(controls) else { return nil }
        return (more, state.viewport)
    }

    @MainActor
    private static func chooseRotation(_ title: String, in app: XCUIApplication, sideways: Bool) throws {
        var more: (element: XCUIElement, viewport: RotationViewport)?
        XCTAssertTrue(eventually(for: 6) {
            more = rotationMore(in: app, sideways: sideways)
            return more != nil
        }, "The current player viewport did not expose its enabled More control.")
        let menu = try XCTUnwrap(more)
        menu.element.tap()
        XCTAssertTrue(eventually(for: 5) {
            // UIKit may add a window for this popup. Revalidate the single
            // original accessibility-bound player window and its live frame;
            // never substitute the first/current popup for that identity.
            let viewport = menu.viewport
            guard app.state == .runningForeground, viewport.window.exists,
                  viewport.window.frame == viewport.frame else { return false }
            let options = rotationCandidates([title], from: app.descendants(matching: .any), in: viewport.frame)
                .filter { $0.element.elementType == .button || $0.element.elementType == .menuItem }
            guard let action = liveRotationElement(options) else { return false }
            action.tap()
            return true
        }, "The exact native rotation menu action was not usable over the original player window.")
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
              value.hasPrefix("已播放 "), value.hasSuffix(" 秒，共 \(clipSeconds) 秒") else { return nil }
        let seconds = Int(value.dropFirst("已播放 ".count).dropLast(" 秒，共 \(clipSeconds) 秒".count))
        guard let seconds, (0...clipSeconds).contains(seconds) else { return nil }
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
