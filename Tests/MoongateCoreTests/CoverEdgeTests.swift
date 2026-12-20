import AppKit
import MoongateMobileCore
import SwiftUI
import XCTest
@testable import Moongate

/// A cover's bottom edge: the hover buttons and the watched line share it
/// without ever sitting on each other. A running task is a ring at the top.
@MainActor
final class CoverEdgeTests: XCTestCase {
    private func card(watched: Double? = nil, activity: ItemCard.Activity? = nil) -> ItemCard {
        ItemCard(
            id: UUID(), title: "Video", coverURL: nil,
            status: LibraryStatusLine(text: "", symbol: "", tone: .normal, isComplete: activity == nil),
            activity: activity, failure: nil, isPinned: false, site: "YouTube", addedAt: Date(),
            watched: watched.map { PlaybackPosition(seconds: $0 * 600, duration: 600, savedAt: Date()) }
        )
    }

    private let running = ItemCard.Activity(progress: 0.4, isPaused: false, detail: "")

    func testTheStripIsTheWatchedLineElseNothing() {
        XCTAssertEqual(CoverStrip(card()), .none)
        XCTAssertEqual(CoverStrip(card(watched: 0)), .none, "Not started: no line")
        XCTAssertEqual(CoverStrip(card(watched: 0.3)), .watched(0.3))
        XCTAssertEqual(CoverStrip(card(watched: 0.3, activity: running)), .none,
                       "A running task is the ring at the top; the line waits until it is done")
        XCTAssertEqual(CoverStrip(card(activity: running)), .none, "Work is never drawn as a line at the foot")
        XCTAssertEqual(CoverStrip.watched(0.3).bottomInset, Spacing.md)
        XCTAssertEqual(CoverStrip.none.bottomInset, Spacing.md)
    }

    private func height<V: View>(_ view: V) -> CGFloat {
        NSHostingView(rootView: view.frame(width: 240)).fittingSize.height
    }

    private var buttons: some View {
        HStack(spacing: 0) {
            RoundGlassButton(title: "Play", systemImage: "play.fill", diameter: HeroButtonMetrics.cardButtonDiameter) {}
            Spacer(minLength: 0)
            MoreMenuButton(title: "More", diameter: HeroButtonMetrics.cardButtonDiameter) { Button("A") {} }
        }
    }

    /// Measured: the buttons stack above the strip with a gap, so the line
    /// stays whole under the pointer.
    func testTheButtonsSitAboveTheStripNeverOnIt() {
        let diameter = HeroButtonMetrics.cardButtonDiameter
        let line = WatchedProgressLine.height
        let strips: [CoverStrip] = [.none, .watched(0.5)]
        for strip in strips {
            let atRest = height(CoverBottomEdge(strip: strip) { EmptyView() })
            let hovered = height(CoverBottomEdge(strip: strip) { buttons })
            if case .none = strip {
                XCTAssertEqual(atRest, Spacing.md)
                XCTAssertEqual(hovered, diameter + Spacing.md, "Alone, the buttons keep the corner inset")
            } else {
                XCTAssertEqual(hovered, atRest + diameter + Spacing.sm, "\(strip): the buttons add their own row")
            }
        }
        XCTAssertEqual(height(CoverBottomEdge(strip: .watched(0.5)) { EmptyView() }), line + Spacing.md,
                       "At rest the line is where it always was")
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/Moongate/" + path), encoding: .utf8)
    }

    /// Every cover draws its bottom edge in one place; Home's card passes its
    /// buttons into it instead of laying its own over the cover.
    func testEveryCoverSharesOneBottomEdge() throws {
        let cell = try source("Browse/CoverCell.swift")
        let home = try source("Home/HomeView.swift")
        XCTAssertTrue(cell.contains("CoverBottomEdge(strip: strip, timeLeft: timeLeft) { controls }"))
        XCTAssertEqual(cell.components(separatedBy: ".overlay(alignment: .bottom)").count - 1, 1,
                       "No second overlay on the bottom edge")
        XCTAssertTrue(home.contains("showsDoneStatus: false, showsProgress: showsProgress"))
        XCTAssertFalse(home.contains("cell.size.width * 9 / 16"), "No buttons placed over the cover by hand")
    }

    // The decorative progress strip is ignored by VoiceOver, so counting
    // accessible Play buttons alone would miss a second visible Play glyph.
    func testWatchedStripHasNoPlayGlyphOfItsOwn() throws {
        let cell = try source("Browse/CoverCell.swift")
        let start = try XCTUnwrap(cell.range(of: "private var stripView: some View"))
        let end = try XCTUnwrap(cell.range(of: "extension ItemCard", range: start.upperBound..<cell.endIndex))
        let strip = cell[start.upperBound..<end.lowerBound]
        XCTAssertFalse(strip.contains(#""play.fill""#))
        XCTAssertTrue(strip.contains("WatchedProgressLine(fraction: fraction)"))
        XCTAssertTrue(strip.contains("Text(timeLeft)"))
    }

    func testHomeCardKeepsOneDirectAccessibilityActivation() throws {
        let home = try source("Home/HomeView.swift")
        let card = try XCTUnwrap(home.range(of: "private struct HomeCard: View"))
        let controls = try XCTUnwrap(home.range(of: "private var buttons: some View", range: card.upperBound..<home.endIndex))
        let cardBody = home[card.upperBound..<controls.lowerBound]
        XCTAssertEqual(cardBody.components(separatedBy: ".accessibilityAction { open(card.id) }").count - 1, 1)
        XCTAssertFalse(cardBody.contains("Button(localizer.t(L.Library.play))"),
                       "VoiceOver's default press already follows the card's normal open/resume route")
        XCTAssertTrue(cardBody.contains("Button(localizer.t(L.Library.playFromBeginning)) { playFromBeginning(card.id) }"))
        XCTAssertTrue(cardBody.contains("Button(localizer.t(L.Library.viewDetails)) { showDetail(card.id) }"))
        XCTAssertTrue(cardBody.contains(".onTapGesture { open(card.id) }"))
        XCTAssertTrue(home[controls.upperBound...].contains(#"systemImage: "play.fill""#),
                      "Keep the visible hover Play button")
    }

    /// As on Apple TV: only 继续观看 says where a video was left. The grid,
    /// the library and the other shelves show the picture and the title.
    func testOnlyContinueWatchingDrawsWhereItWasLeft() throws {
        let cell = try source("Browse/CoverCell.swift")
        let home = try source("Home/HomeView.swift")
        XCTAssertTrue(cell.contains("var showsProgress = false"), "Off unless asked for")
        XCTAssertTrue(cell.contains("showsProgress ? CoverStrip(card) : .none"))
        XCTAssertTrue(home.contains("showsProgress: shelf.kind == .continueWatching"))
        XCTAssertTrue(home.contains("isFocused: focusedID(in: .grid) == card.id, showsProgress: false"))
    }

    /// Home's picture: the dots and Next share the title's row instead of
    /// lying over it, and keep their room while the pointer is away. A
    /// shelf leaves room for the ring its row would otherwise cut off.
    func testHomesPictureAndShelvesKeepTheirPartsApart() throws {
        let home = try source("Home/HomeView.swift")
        let banner = try source("Detail/HeroBanner.swift")
        XCTAssertFalse(home.contains(".overlay(alignment: .bottomTrailing) { paging"))
        // The dots and Next are the shared picture's accessory, in the words' row.
        XCTAssertNotNil(banner.range(of: #"Spacer\(minLength: 0\)\s*accessory\(\)"#, options: .regularExpression))
        XCTAssertNotNil(home.range(of: #"accessory: \{\s*paging"#, options: .regularExpression))
        XCTAssertTrue(home.contains(".opacity(isHovered ? 1 : 0)"), "Next keeps its room")
        XCTAssertFalse(home.contains("if isHovered {"))
        XCTAssertTrue(home.contains(".contentMargins(.vertical, CoverFrame.ringGap, for: .scrollContent)"))
    }
}
