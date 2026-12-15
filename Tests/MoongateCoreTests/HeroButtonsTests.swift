import AppKit
import MoongateCore
import MoongateMobileCore
import SwiftUI
import XCTest
@testable import Moongate

/// The picture's Play with its watched part, and the round buttons beside it.
@MainActor
final class HeroButtonsTests: XCTestCase {
    // MARK: Fill

    func testTheSolidPartFollowsHowMuchWasWatched() {
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 200, fraction: 0.3), 60)
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 200, fraction: 1), 200)
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 200, fraction: 1.4), 200, "Never past the capsule")
    }

    func testOnePercentStillShowsASliver() {
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 200, fraction: 0.01), HeroButtonMetrics.minimumFill)
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 200, fraction: 0), HeroButtonMetrics.minimumFill)
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 6, fraction: 0.01), 6, "The minimum never overflows a tiny capsule")
    }

    func testNotStartedOrFinishedIsAllWhite() {
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 181, fraction: nil), 181)
        XCTAssertEqual(HeroButtonMetrics.fillWidth(total: 0, fraction: 0.5), 0)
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

    func testResumeSaysMinutesLeftAndPercentWatched() {
        let localizer = Localizer(language: .zhHans)
        // 54 minutes, 30 % watched: 37.8 minutes left, shown as 38.
        let button = ResumeButton(
            card: card(watched: PlaybackPosition(seconds: 972, duration: 3240, savedAt: Date())), localizer: localizer
        ) {}
        XCTAssertEqual(button.title, "继续播放 · 剩 38 分钟")
        XCTAssertEqual(button.accessibilityLabel, "继续播放，剩 38 分钟，已看 30%")
        XCTAssertEqual(button.fraction ?? 0, 0.3, accuracy: 0.0001)

        let english = ResumeButton(
            card: card(watched: PlaybackPosition(seconds: 972, duration: 3240, savedAt: Date())),
            localizer: Localizer(language: .en)
        ) {}
        XCTAssertEqual(english.accessibilityLabel, "Resume, 38 min left, 30% watched")
    }

    func testAVideoWithNoProgressShownIsPlainPlay() {
        let localizer = Localizer(language: .zhHans)
        let fresh = ResumeButton(card: card(watched: nil), localizer: localizer) {}
        XCTAssertNil(fresh.fraction)
        XCTAssertEqual(fresh.title, localizer.t(L.Library.play))
        XCTAssertEqual(fresh.accessibilityLabel, fresh.title)

        // A task running on it: its bar comes first, so Play shows no progress.
        let working = ResumeButton(
            card: card(
                watched: PlaybackPosition(seconds: 90, duration: 600, savedAt: Date()),
                activity: .init(progress: 0.5, isPaused: false, detail: "")
            ),
            localizer: localizer
        ) {}
        XCTAssertNil(working.fraction)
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

    private var systemCapsule: CGSize {
        size(
            Button {} label: { Label("继续播放 · 剩 38 分钟", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(.white).controlSize(.extraLarge)
        )
    }

    func testPlayKeepsTheExtraLargeCapsuleSize() {
        XCTAssertEqual(systemCapsule.height, HeroButtonMetrics.capsuleHeight, "The constant follows the system's capsule")
        for fraction in [nil, 0.3] as [Double?] {
            let resume = size(ResumeButton(title: "继续播放 · 剩 38 分钟", fraction: fraction, accessibilityLabel: "") {})
            XCTAssertEqual(resume, systemCapsule)
        }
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
