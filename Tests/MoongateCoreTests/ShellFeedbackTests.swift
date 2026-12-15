import Foundation
import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// The main window's shell: the title's second line, the notices and toasts, the
/// search that finds nothing in one filter, and what the completion notification says.
@MainActor
final class ShellFeedbackTests: XCTestCase {
    private let localizer = Localizer(language: .zhHans)

    // MARK: Subtitle

    /// The title says where you are; the line under it only says what is not on
    /// screen otherwise.
    func testTheSubtitleIsEmptyUnlessSeveralAreSelectedOrASearchRuns() {
        func subtitle(_ selected: Int, searching: Bool, results: Int = 12) -> String {
            LibrarySubtitleWording.subtitle(
                selectionCount: selected, isSearching: searching, resultCount: results, localizer: localizer
            )
        }
        XCTAssertEqual(subtitle(0, searching: false), "", "Not N videos all the time")
        XCTAssertEqual(subtitle(1, searching: false), "")
        XCTAssertEqual(subtitle(3, searching: false), localizer.t(L.Library.selectedCount, 3))
        XCTAssertEqual(subtitle(0, searching: true, results: 4), localizer.t(L.Library.itemCount, 4))
        XCTAssertEqual(subtitle(2, searching: true), localizer.t(L.Library.selectedCount, 2), "The selection wins")
    }

    // MARK: Search

    func testASearchInOneFilterOffersAllVideos() {
        XCTAssertFalse(BrowseEmptyState.offersSearchInAll(destination: .all), "All uses the system's view")
        XCTAssertFalse(BrowseEmptyState.offersSearchInAll(destination: .home), "Home already searches all videos")
        for destination: LibraryWorkspaceModel.SidebarDestination in [.active, .completed, .needsAttention, .pinned, .tag("x")] {
            XCTAssertTrue(BrowseEmptyState.offersSearchInAll(destination: destination), "\(destination)")
        }
        XCTAssertEqual(localizer.t(L.Library.searchAllVideos), "在全部视频中搜索")
        XCTAssertEqual(localizer.t(L.Library.noSearchResults, "猫"), "没有找到“猫”")
    }

    // MARK: Toasts

    /// A warning can run to three lines and asks for something; plain news is short.
    func testWarningsStayTwiceAsLongAsNews() {
        XCTAssertEqual(LibraryWorkspaceModel.Toast.Style.info.duration, .seconds(4))
        XCTAssertEqual(LibraryWorkspaceModel.Toast.Style.warning.duration, .seconds(8))
    }

    /// The player has the system playback bar at the bottom, and a video's
    /// page its Play and round buttons: a message there would cover them.
    func testToastsHangBelowTheToolbarOnAVideosPage() {
        XCTAssertEqual(FeedbackGlass.alignment(on: .library), .bottom)
        XCTAssertEqual(FeedbackGlass.alignment(on: .detail), .top)
        XCTAssertEqual(FeedbackGlass.alignment(on: .player), .top)
    }

    func testTheShellPlacesFeedbackOverTheContentAndWarnsAboutDropsWithoutLinks() throws {
        let shell = try source("Shell/BrowseShell.swift")
        // The library keeps it at the bottom; a video's page and the player hang it at the top.
        XCTAssertTrue(shell.contains(".overlay(alignment: FeedbackGlass.alignment(on: browse.page))"))
        XCTAssertFalse(shell.contains(".overlay(alignment: .bottom) {\n            FeedbackGlass"),
                       "Not over the sidebar any more")
        let drop = try XCTUnwrap(shell.range(of: ".dropDestination(for: String.self)").map { String(shell[$0.upperBound...].prefix(600)) })
        XCTAssertTrue(drop.contains("workspace.showToast(localizer.t(L.Library.dropHasNoLinks), style: .warning)"),
                      "The hint said it could be downloaded; nothing happening needs a reason")
        XCTAssertEqual(localizer.t(L.Library.dropHasNoLinks), "没有找到视频链接")

        // The notices are a safe-area bar: the system draws the scroll edge, no own background.
        XCTAssertTrue(shell.contains(".safeAreaBar(edge: .bottom) { notices }"))
        let notices = try source("LibraryRestoreViews.swift")
        let body = try XCTUnwrap(notices.range(of: "struct LibraryNotices").map { String(notices[$0.lowerBound...].prefix(3000)) })
        XCTAssertFalse(body.contains(".background(.bar)"))
        XCTAssertFalse(body.contains("Divider()"))
    }

    func testOnlyTwoSidebarRowsCountAndNeedsAttentionTurnsOrangeOnlyInItsIcon() throws {
        let sidebar = try source("LibrarySidebar.swift")
        XCTAssertTrue(sidebar.contains("badgeFilter: .active"))
        XCTAssertTrue(sidebar.contains("badgeFilter: .needsAttention"))
        XCTAssertTrue(sidebar.contains("attentionTint: workspace.needsAttentionCount > 0"))
        XCTAssertTrue(sidebar.contains("Image(systemName: systemImage).foregroundStyle(.orange)"))
        XCTAssertFalse(sidebar.contains("Text(title).foregroundStyle"), "Orange text does not reach 4.5:1")
    }

    /// Like Pinned: the row is there while something needs attention, or
    /// while it is open, so it does not vanish from under the pointer.
    func testNeedsAttentionShowsOnlyWhenItHasSomethingOrIsOpen() throws {
        let sidebar = try source("LibrarySidebar.swift")
        XCTAssertTrue(sidebar.contains(
            // Videos and links that could not be read, as Home counts them.
            "if workspace.needsAttentionCount > 0 || workspace.sidebarDestination == .needsAttention {"
        ))
        let home = try source("Home/HomeView.swift")
        XCTAssertTrue(home.contains("L.Home.needsAttentionCount"), "Home keeps its way in")
    }

    /// Importing has a place on screen, not only in File and by dropping.
    func testImportingIsOfferedInTheAddPopoverAndTheEmptyLibrary() throws {
        let popover = try source("Add/AddPopover.swift")
        XCTAssertTrue(popover.contains(".accessibilityLabel(localizer.t(L.Import.fromMac))"), "An icon, named in words")
        let shell = try source("Shell/BrowseShell.swift")
        XCTAssertTrue(shell.contains("DispatchQueue.main.async { chooseVideosToImport() }"), "＋ goes to the same panel")
        XCTAssertTrue(shell.contains("if let window = NSApp.mainWindow ?? NSApp.keyWindow {"),
                      "The panel hangs from the window, not from the closing popover")
        XCTAssertTrue(shell.contains("Button(localizer.t(L.Import.menuItem)) { chooseVideosToImport() }"),
                      "The empty library offers importing beside a new download")
        for language in ResolvedLanguage.allCases {
            XCTAssertNotEqual(LocalizedStrings.string(L.Import.fromMac, language: language), L.Import.fromMac)
        }
        XCTAssertEqual(LocalizedStrings.string(L.Import.fromMac, language: .zhHans), "从 Mac 导入视频")
    }

    func testTheToolbarHasNoExportAndTheActivityPopoverKeepsItsWidth() throws {
        let shell = try source("Shell/BrowseShell.swift")
        XCTAssertFalse(shell.contains("square.and.arrow.up.on.square"), "Export is in File and the context menu")
        XCTAssertFalse(shell.contains("L.Export.toolbarHelp"))
        let activity = try source("Shell/ActivityButton.swift")
        XCTAssertEqual(activity.components(separatedBy: "Layout.activityPopoverWidth").count - 1, 2,
                       "Idle and busy, the same width")
        XCTAssertFalse(activity.contains("width: 320"))
        XCTAssertFalse(activity.contains("width: 72, height: 41"), "Rows use the row thumbnail")
    }

    // MARK: Notifications

    func testTheCompletionNotificationSaysWhatIsLeft() {
        let previous = CoreL10n.language
        CoreL10n.setLanguage(.zhHans)
        defer { CoreL10n.setLanguage(previous) }
        let notifier = SystemQueueCompletionNotifier(settingsProvider: { AppSettings() }, canPost: { false })
        func notice(completed: Int, partial: Int = 0, failed: Int = 0, titles: [String]) -> QueueCompletionNotification {
            QueueCompletionNotification(
                completedCount: completed, partialFailureCount: partial, failedCount: failed, cancelledCount: 0,
                titles: titles, libraryItemIDs: titles.map { _ in UUID() }
            )
        }

        XCTAssertEqual(notifier.body(for: notice(completed: 1, titles: ["第 1 集"])), "第 1 集")
        XCTAssertEqual(notifier.body(for: notice(completed: 1, partial: 1, titles: ["第 1 集"])), "第 1 集\n字幕没做完",
                       "One video whose subtitles were not finished says so")
        XCTAssertEqual(notifier.body(for: notice(completed: 3, titles: ["第 1 集", "第 2 集", "第 3 集"])),
                       "第 1 集 等 3 个视频", "Not 本批任务已完成, which repeats the title")
        XCTAssertEqual(
            notifier.body(for: notice(completed: 3, partial: 2, failed: 1, titles: ["第 1 集", "第 2 集", "第 3 集"])),
            "第 1 集 等 3 个视频\n2 个视频的字幕没做完\n另有 1 个需要处理"
        )
        XCTAssertFalse(notifier.body(for: notice(completed: 2, titles: ["a", "b"])).contains("本批"))
    }

    // MARK: Helpers

    private func source(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate").appendingPathComponent(path))
    }
}
