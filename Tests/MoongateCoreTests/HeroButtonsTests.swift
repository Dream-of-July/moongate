import AppKit
import MoongateCore
import MoongateMobileCore
import SwiftUI
import XCTest
@testable import Moongate

/// The picture's Play, the time left beside it, and the round buttons.
@MainActor
final class HeroButtonsTests: XCTestCase {
    func testBannerUsesThePlatformNameOnlyForKnownHosts() {
        func name(_ site: String, _ language: AppLanguage = .zhHans) -> String {
            DetailWording.infoLine(site: site, duration: nil, subtitles: nil, localizer: Localizer(language: language))
        }
        XCTAssertEqual(name("m.youtube.com"), "YouTube")
        XCTAssertEqual(name("youtu.be"), "YouTube")
        XCTAssertEqual(name("b23.tv"), "哔哩哔哩")
        XCTAssertEqual(name("www.bilibili.com", .zhHant), "嗶哩嗶哩")
        XCTAssertEqual(name("bilibili.com", .en), "Bilibili")
        XCTAssertEqual(name("youtube.com.example"), "youtube.com.example")
        XCTAssertEqual(name(""), "")
    }

    // MARK: Time left

    func testTheTimeLeftIsShortAndCountsHoursPastAnHour() {
        let zh = Localizer(language: .zhHans)
        func left(_ seconds: Double, of duration: Double, _ localizer: Localizer) -> String {
            HomeShelves.timeLeft(PlaybackPosition(seconds: seconds, duration: duration, savedAt: Date()), localizer: localizer)
        }
        XCTAssertEqual(left(972, of: 3240, zh), "剩 38 分钟")
        XCTAssertEqual(left(0, of: 6780, zh), "剩 1 小时 53 分")
        XCTAssertEqual(left(600, of: 7800, zh), "剩 2 小时")
        XCTAssertEqual(left(3239, of: 3240, zh), "剩 1 分钟", "Never 0 minutes while part way")
        XCTAssertEqual(left(0, of: 6780, Localizer(language: .en)), "1 hr 53 min left")
        XCTAssertEqual(left(0, of: 6780, Localizer(language: .zhHant)), "剩 1 小時 53 分")
    }

    func testPartWayTheInfoLineSaysTheTimeLeftInPlaceOfTheLength() {
        let zh = Localizer(language: .zhHans)
        let whole = DetailWording.infoLine(site: "YouTube", duration: 3240, subtitles: nil, localizer: zh)
        let partWay = DetailWording.infoLine(
            site: "YouTube", duration: 3240, timeLeft: "剩 38 分钟", subtitles: nil, localizer: zh
        )
        XCTAssertEqual(partWay, "YouTube · 剩 38 分钟")
        XCTAssertNotEqual(whole, partWay)
        XCTAssertFalse(partWay.contains(DetailWording.duration(3240, localizer: zh) ?? "—"), "Not both")
    }

    func testTheTimeLeftStringsExistInEveryLanguage() {
        for key in [L.Home.minutesLeft, L.Home.hoursLeft, L.Home.hoursMinutesLeft] {
            for language in ResolvedLanguage.allCases {
                XCTAssertNotEqual(LocalizedStrings.string(key, language: language), key, "\(key) in \(language)")
            }
        }
    }

    func testThePercentReadAloudIsNeverZeroOrAHundredPartWay() {
        XCTAssertEqual(HeroButtonMetrics.watchedPercent(0.3), 30)
        XCTAssertEqual(HeroButtonMetrics.watchedPercent(0.001), 1)
        XCTAssertEqual(HeroButtonMetrics.watchedPercent(0.999), 99)
    }

    // MARK: Wording

    private func card(watched: PlaybackPosition?, activity: ItemCard.Activity? = nil) -> ItemCard {
        ItemCard(
            id: UUID(), title: "A Video", coverURL: nil,
            status: LibraryStatusLine(text: "Done", symbol: "", tone: .normal),
            activity: activity, failure: nil, isPinned: false, site: "",
            addedAt: Date(timeIntervalSince1970: 0), watched: watched
        )
    }

    /// Resume is white for the share watched and glass after it,
    /// never less than its rounded end; Play is all white.
    func testResumeIsWhiteForTheShareWatched() {
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 200, fraction: nil), 200)
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 200, fraction: 0.3), 60)
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 200, fraction: 0.01), HeroButtonMetrics.capsuleHeight / 2)
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 200, fraction: 1.4), 200)
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 0, fraction: 0.5), 0)
    }

    func testResumeIsShortAndVoiceOverSaysMinutesLeftAndPercent() {
        let localizer = Localizer(language: .zhHans)
        // 54 minutes, 30 % watched: 37.8 minutes left, read as 38. The
        // capsule's words stay short; its white share shows how far along.
        let button = ResumeButton(
            card: card(watched: PlaybackPosition(seconds: 972, duration: 3240, savedAt: Date())), localizer: localizer
        ) {}
        XCTAssertEqual(button.title, "继续播放")
        XCTAssertEqual(button.fraction ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(button.accessibilityLabel, "继续播放，剩 38 分钟，已看 30%")

        let english = ResumeButton(
            card: card(watched: PlaybackPosition(seconds: 972, duration: 3240, savedAt: Date())),
            localizer: Localizer(language: .en)
        ) {}
        XCTAssertEqual(english.title, "Resume")
        XCTAssertEqual(english.accessibilityLabel, "Resume, 38 min left, 30% watched")
        let traditional = ResumeButton(
            card: card(watched: PlaybackPosition(seconds: 972, duration: 3240, savedAt: Date())),
            localizer: Localizer(language: .zhHant)
        ) {}
        XCTAssertEqual(traditional.title, "繼續播放")
    }

    func testAVideoWithNoProgressShownIsPlainPlay() {
        let localizer = Localizer(language: .zhHans)
        let fresh = ResumeButton(card: card(watched: nil), localizer: localizer) {}
        XCTAssertEqual(fresh.title, localizer.t(L.Library.play))
        XCTAssertEqual(fresh.accessibilityLabel, fresh.title)

        // A task running on it: its ring comes first, so Play shows no progress.
        let working = ResumeButton(
            card: card(
                watched: PlaybackPosition(seconds: 90, duration: 600, savedAt: Date()),
                activity: .init(progress: 0.5, isPaused: false, detail: "")
            ),
            localizer: localizer
        ) {}
        XCTAssertEqual(working.title, localizer.t(L.Library.play))
    }

    func testTheSpokenStringExistsInEveryLanguage() {
        for language in ResolvedLanguage.allCases {
            XCTAssertNotEqual(LocalizedStrings.string(L.Home.resumeAccessibility, language: language), L.Home.resumeAccessibility)
        }
        XCTAssertEqual(LocalizedStrings.format(L.Home.resumeAccessibility, language: .zhHant, [5, 40]), "繼續播放，剩 5 分鐘，已看 40%")
    }

    // MARK: Hover

    func testACardKeepsItsButtonsWhileItsMenuIsOpen() {
        var hover = HomeCardHover()
        XCTAssertFalse(hover.showsButtons)
        hover.pointer(inside: true)
        XCTAssertTrue(hover.showsButtons)
        // Clicking "…": the menu begins tracking, then the pointer counts as gone.
        hover.menuBegan()
        hover.pointer(inside: false)
        XCTAssertTrue(hover.showsButtons, "The menu would close with its button")
        XCTAssertFalse(hover.isPointerInside, "No hover highlight while the pointer is away")
        hover.menuEnded()
        XCTAssertFalse(hover.showsButtons)
    }

    func testASubmenuClosingKeepsTheCardsMenuOpen() {
        var hover = HomeCardHover()
        hover.pointer(inside: true)
        hover.menuBegan()
        hover.pointer(inside: false)
        // Export or Share opens and closes inside the "…" menu.
        hover.menuBegan()
        hover.menuEnded()
        XCTAssertTrue(hover.showsButtons, "The outer menu is still open")
        hover.menuEnded()
        XCTAssertFalse(hover.showsButtons)
        hover.menuEnded()
        hover.pointer(inside: true)
        hover.menuBegan()
        hover.pointer(inside: false)
        hover.menuEnded()
        XCTAssertFalse(hover.showsButtons, "An extra end never leaves the count below zero")
    }

    func testAMenuOpenedElsewhereDoesNotHoldACard() {
        var hover = HomeCardHover()
        hover.menuBegan()
        XCTAssertFalse(hover.showsButtons, "The menu bar or another card's menu")
        hover.menuEnded()
        hover.pointer(inside: true)
        hover.pointer(inside: false)
        XCTAssertFalse(hover.showsButtons)
    }

    // MARK: Sizes, measured

    private func size<V: View>(_ view: V) -> CGSize { NSHostingView(rootView: view).fittingSize }

    func testPlayIsFortyPointsTallAndAtLeast160Wide() {
        XCTAssertEqual(HeroButtonMetrics.capsuleHeight, 40)
        XCTAssertEqual(HeroButtonMetrics.capsuleMinimumWidth, 160)
        let play = size(ResumeButton(title: "播放", accessibilityLabel: "") {})
        XCTAssertEqual(play, CGSize(width: 160, height: 40), "A short title keeps the capsule's width")
        let resume = size(ResumeButton(title: "继续播放", accessibilityLabel: "") {})
        XCTAssertEqual(resume.height, 40)
        XCTAssertGreaterThanOrEqual(resume.width, 160)
        let long = size(ResumeButton(title: "Resume Playback From Here", accessibilityLabel: "") {})
        XCTAssertEqual(long.height, 40)
        XCTAssertGreaterThan(long.width, 160, "A longer title widens it rather than being cut")
    }

    func testAFixAndTheSubtitleAnswersAreAsLargeAsPlay() {
        let fix = size(
            Button {} label: { Label("重新下载", systemImage: "arrow.clockwise") }
                .buttonStyle(HeroCapsuleButtonStyle())
        )
        XCTAssertEqual(fix, CGSize(width: 160, height: 40))
        let answer = size(Button("用 AI 翻译") {}.buttonStyle(HeroGlassCapsuleButtonStyle()))
        XCTAssertEqual(answer, CGSize(width: 160, height: 40))
    }

    func testTheMoreMenuIsAsBigAsTheButtonBesideIt() {
        for diameter in [HeroButtonMetrics.capsuleHeight, HeroButtonMetrics.cardButtonDiameter] {
            let more = size(MoreMenuButton(title: "More", diameter: diameter) { Button("A") {} })
            let round = size(RoundGlassButton(title: "Play", systemImage: "play.fill", diameter: diameter) {})
            XCTAssertEqual(more, CGSize(width: diameter, height: diameter))
            XCTAssertEqual(round, more)
        }
    }

    // MARK: Wiring

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/Moongate/" + path), encoding: .utf8)
    }

    func testThePictureTheVideosPageAndCardsShareTheButtons() throws {
        let home = try source("Home/HomeView.swift")
        let page = try source("Detail/DetailPage.swift")
        // From Beginning and Pin are in "…" now (12-16): no round buttons on the picture.
        XCTAssertFalse(page.contains("RoundGlassButton("), "Only Play and \"…\" on the picture")
        XCTAssertTrue(page.contains("buttonStyle(HeroCapsuleButtonStyle())"), "A fix is Play's capsule")
        XCTAssertFalse(page.contains("DetailMainButtonStyle"))
        XCTAssertTrue(home.contains("ResumeButton(card: card, localizer: localizer) { play(card.id) }"))
        XCTAssertTrue(page.contains("ResumeButton(card: card, localizer: localizer) { browse.open(itemID) }"))
        XCTAssertFalse(page.contains(".frame(height: 3)"), "No separate line under the button")
        XCTAssertEqual(home.components(separatedBy: "MoreMenuButton(").count - 1, 2, "The picture and a card")
        XCTAssertEqual(page.components(separatedBy: "MoreMenuButton(").count - 1, 1)
        XCTAssertFalse(home.contains("                Menu { menu(card.id) }"), "No bare Menu that ignores its size")
        XCTAssertFalse(page.contains("Menu {"))
        // A card's buttons follow the hover state that outlasts an open menu.
        XCTAssertTrue(home.contains("if hover.showsButtons, card.link == nil {"))
        XCTAssertTrue(home.contains("NSMenu.didBeginTrackingNotification"))
        XCTAssertTrue(home.contains("NSMenu.didEndTrackingNotification"))
        XCTAssertTrue(home.contains(".contextMenu { menu(card.id) }"), "The same entries as the context menu")
    }
}
