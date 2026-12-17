import AppKit
import AVFoundation
import Foundation
import MoongateMobileCore
import XCTest
@testable import Moongate

@MainActor
final class CommandsTests: XCTestCase {
    private let a = UUID()
    private let b = UUID()
    private let c = UUID()

    /// A small library: `a` pinned with a file and a link, `b` running
    /// without a file, `c` plain with a file.
    private func facts(missing: Set<UUID> = []) -> BrowseCommandAvailability.Facts {
        let a = a, b = b
        return BrowseCommandAvailability.Facts(
            exists: { !missing.contains($0) },
            isPinned: { $0 == a },
            hasFile: { $0 != b },
            hasSourceLink: { $0 == a }
        )
    }

    private func evaluate(
        _ selection: Set<UUID>, open: UUID? = nil, missing: Set<UUID> = []
    ) -> BrowseCommandAvailability {
        BrowseCommandAvailability.evaluate(
            selection: selection, openItemID: open, order: [a, b, c], facts: facts(missing: missing)
        )
    }

    // MARK: Enablement

    func testNothingSelectedLeavesOnlyTheLibraryCommands() {
        let result = evaluate([])
        XCTAssertEqual(result.targets, [])
        XCTAssertFalse(result.canOpen)
        XCTAssertFalse(result.canReveal)
        XCTAssertFalse(result.canCopySourceLink)
        XCTAssertNil(result.pinChange)
        XCTAssertFalse(result.canGoBack)
        XCTAssertTrue(result.canShowActivity)
    }

    func testOneVideoAllowsWhatItsStateAllows() {
        let pinned = evaluate([a])
        XCTAssertEqual(pinned.single, a)
        XCTAssertTrue(pinned.canOpen)
        XCTAssertTrue(pinned.canReveal)
        XCTAssertTrue(pinned.canCopySourceLink)
        XCTAssertEqual(pinned.pinChange, .unpin)

        let running = evaluate([b])
        XCTAssertTrue(running.canOpen, "A running task still has a page")
        XCTAssertFalse(running.canReveal)
        XCTAssertFalse(running.canCopySourceLink)
        XCTAssertEqual(running.pinChange, .pin)
    }

    /// Grid, list and Sort By have nothing to arrange on a video's page, and Quick Look
    /// previews the library's selection: all are disabled there.
    func testArrangingAndQuickLookAreForTheLibraryPage() {
        let library = evaluate([a])
        XCTAssertTrue(library.canArrange(hasWindow: true))
        XCTAssertFalse(library.canArrange(hasWindow: false), "No window, nothing to arrange")
        XCTAssertTrue(library.canQuickLook)
        XCTAssertFalse(evaluate([b]).canQuickLook, "No file to preview")
        XCTAssertFalse(evaluate([]).canQuickLook)

        let player = evaluate([], open: a)
        XCTAssertFalse(player.canArrange(hasWindow: true))
        XCTAssertFalse(player.canQuickLook)

        var home = evaluate([a])
        home.showsHome = true
        XCTAssertFalse(home.canQuickLook, "The home page has no grid to preview from")
    }

    /// The Video menu's task item stays in place: named for the video's action,
    /// disabled when there is none, and Retry for a failed link card.
    func testTheVideoMenuHasOneFixedTaskItem() {
        let localizer = Localizer(language: .zhHans)
        func title(_ slot: VideoMenuTaskSlot) -> String { slot.title(localizer: localizer) { _ in false } }

        var actions = BrowseItemActions()
        XCTAssertEqual(VideoMenuTaskSlot.resolve(actions: actions, pending: nil), .unavailable)
        XCTAssertEqual(title(.unavailable), localizer.t(L.Library.start))
        XCTAssertFalse(VideoMenuTaskSlot.unavailable.isEnabled)

        let pause = BrowseItemEntry(command: .primary(.pause), targets: [a])
        actions.task = [pause]
        XCTAssertEqual(VideoMenuTaskSlot.resolve(actions: actions, pending: nil), .entry(pause))
        XCTAssertEqual(title(.entry(pause)), localizer.t(L.Library.pause))

        for covered in [LibraryWorkspaceModel.ItemAction.play, .revealInFinder] {
            actions.task = [BrowseItemEntry(command: .primary(covered), targets: [a])]
            XCTAssertEqual(VideoMenuTaskSlot.resolve(actions: actions, pending: nil), .unavailable,
                           "Open and Show in Finder have their own items")
        }

        let retrying = PendingAddCommands(retry: {}, remove: {}, copyLink: {})
        XCTAssertEqual(VideoMenuTaskSlot.resolve(actions: actions, pending: retrying), .retryPending)
        XCTAssertEqual(title(.retryPending), localizer.t(L.Common.retry))
        let unsupported = PendingAddCommands(retry: nil, remove: {}, copyLink: {})
        // Still named Retry, as for any link card, but greyed out.
        XCTAssertEqual(VideoMenuTaskSlot.resolve(actions: actions, pending: unsupported), .retryPendingUnavailable,
                       "Trying an unsupported link again would only fail again")
        XCTAssertEqual(title(.retryPendingUnavailable), localizer.t(L.Common.retry))
        XCTAssertFalse(VideoMenuTaskSlot.retryPendingUnavailable.isEnabled)
    }

    /// The Help menu has no help book, so it holds the three things it can do.
    func testTheHelpMenuHasThreeItemsAndTheFileMenuNoPasteLinks() throws {
        let app = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/App.swift"))
        let help = try XCTUnwrap(app.range(of: "CommandGroup(replacing: .help) {").map { app[$0.upperBound...] })
        let group = String(help[..<help.range(of: "\n            }\n")!.lowerBound])
        XCTAssertEqual(group.components(separatedBy: "Button(").count - 1, 3)
        XCTAssertTrue(group.contains("L.Diagnostics.exportMenu"))
        XCTAssertTrue(group.contains("L.Update.openReleases"))
        XCTAssertTrue(group.contains("L.App.gitHubPageMenu"))
        XCTAssertFalse(app.contains("CommandGroup(after: .help)"))
        XCTAssertFalse(app.contains("modifiers: [.command, .shift],\n                    opensMainWindow"),
                       "No ⇧⌘V: ⌘N reads the clipboard")
        XCTAssertTrue(app.contains("CommandGroup(replacing: .appInfo)"), "About shows the build marker")
    }

    /// The build marker that the Settings About page showed is in the system About panel.
    func testTheAboutPanelCarriesTheBuildMarker() {
        let stamped = BuildProvenance(infoDictionary: [
            "CFBundleShortVersionString": "0.9.5", "CFBundleVersion": "42",
            "MoongateBuildRevision": "0123456789abcdef", "MoongateBuildDirty": false,
        ])
        XCTAssertEqual(AboutPanel.aboutVersionLabel(stamped), "42 · 0123456789")
        XCTAssertNil(AboutPanel.aboutVersionLabel(BuildProvenance(infoDictionary: [:])),
                     "Without a stamp the system's own line stays")
    }

    /// The About panel names what the app ships under its licence, and nothing it does not ship.
    func testTheAboutPanelCreditsWhatTheAppShips() throws {
        XCTAssertEqual(AboutPanel.creditLines(bundlesWhisperRuntime: false), ["Sparkle · MIT License"])
        XCTAssertEqual(AboutPanel.creditLines(bundlesWhisperRuntime: true),
                       ["Sparkle · MIT License", "whisper.cpp · MIT License"])
        let build = try String(contentsOf: packageRoot().appendingPathComponent("build.sh"), encoding: .utf8)
        XCTAssertTrue(build.contains("<string>© 2026 月之门 · MIT License</string>"), "Copyright line in Info.plist")
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func testSeveralVideosArePinnedTogether() {
        let result = evaluate([c, a])
        XCTAssertEqual(result.targets, [a, c], "In the library's order")
        XCTAssertNil(result.single)
        XCTAssertFalse(result.canOpen)
        XCTAssertTrue(result.canReveal)
        XCTAssertFalse(result.canCopySourceLink)
        XCTAssertEqual(result.pinChange, .pin, "One of them is not pinned yet")

        XCTAssertEqual(evaluate([b, c]).canReveal, true, "Revealed when any of them has a file")
        XCTAssertEqual(evaluate([b]).canReveal, false)
    }

    func testAllPinnedOffersUnpin() {
        let pinnedOnly = BrowseCommandAvailability.evaluate(
            selection: [a, c], openItemID: nil, order: [a, b, c],
            facts: BrowseCommandAvailability.Facts(
                exists: { _ in true }, isPinned: { _ in true }, hasFile: { _ in true },
                hasSourceLink: { _ in true }
            )
        )
        XCTAssertEqual(pinnedOnly.pinChange, .unpin)
    }

    func testVideosThatAreGoneAreNotActedOn() {
        let result = evaluate([a, c], missing: [c])
        XCTAssertEqual(result.targets, [a])
        XCTAssertTrue(evaluate([c], missing: [c]).targets.isEmpty)
        XCTAssertNil(evaluate([c], missing: [c]).pinChange)
    }

    func testTargetsKeepAStableOrderForAnythingNotShown() {
        let hidden = UUID()
        let targets = BrowseCommandAvailability.targets(selection: [hidden, c, a], openItemID: nil, order: [a, b, c])
        XCTAssertEqual(targets, [a, c, hidden])
    }

    // MARK: Back from the player

    func testTheOpenVideoIsWhatTheCommandsActOn() {
        // Opening selects the video; the page shows it, so Open is off.
        let open = evaluate([a], open: a)
        XCTAssertTrue(open.canGoBack)
        XCTAssertFalse(open.canOpen)
        XCTAssertFalse(open.canShowActivity, "The activity button is on the library page")
        XCTAssertEqual(open.targets, [a])

        // A selection left over from the grid does not change that.
        XCTAssertEqual(evaluate([c], open: a).targets, [a])

        // After going back the video is still selected and can be opened again.
        let back = evaluate([a], open: nil)
        XCTAssertFalse(back.canGoBack)
        XCTAssertTrue(back.canOpen)
        XCTAssertEqual(back.targets, [a])
    }

    func testAnOpenVideoThatIsGoneLeavesNothingToActOn() {
        let result = evaluate([a], open: a, missing: [a])
        XCTAssertTrue(result.canGoBack)
        XCTAssertTrue(result.targets.isEmpty)
    }

    // MARK: Inspector toggle and Find on each page

    func testTheInspectorToggleIsNamedForWhatEachPageShowsInIt() {
        func title(_ page: BrowsePage, shown: Bool, _ language: ResolvedLanguage) -> String {
            LocalizedStrings.string(page.inspectorToggle(isShown: shown).titleKey, language: language)
        }
        // The library's inspector holds the video's information.
        XCTAssertEqual(evaluate([a]).page, .library)
        XCTAssertEqual(BrowsePage.library.inspectorToggle(isShown: false).systemImage, "info")
        XCTAssertEqual(title(.library, shown: false, .zhHans), "显示简介")
        XCTAssertEqual(title(.library, shown: true, .zhHans), "隐藏简介")
        XCTAssertEqual(title(.library, shown: false, .en), "Show Info")
        XCTAssertEqual(title(.library, shown: true, .zhHant), "隱藏簡介")

        // A video's page shows its transcript there; the menu item follows the page.
        let open = evaluate([a], open: a)
        XCTAssertEqual(open.page, .player)
        XCTAssertEqual(open.page.inspectorToggle(isShown: true).systemImage, "text.quote")
        XCTAssertEqual(title(.player, shown: false, .zhHans), "显示字幕稿")
        XCTAssertEqual(title(.player, shown: true, .zhHans), "隐藏字幕稿")
        XCTAssertEqual(title(.player, shown: false, .en), "Show Transcript")
        XCTAssertEqual(title(.player, shown: false, .zhHant), "顯示字幕稿")

        XCTAssertEqual(evaluate([a], open: nil).page, .library, "Going back names it for the library again")
    }

    func testTheViewMenuItemIsTheInspectorOnEveryPageAsInFinder() {
        func title(shown: Bool, _ language: ResolvedLanguage) -> String {
            LocalizedStrings.string(BrowsePage.inspectorMenuTitleKey(isShown: shown), language: language)
        }
        XCTAssertEqual(title(shown: false, .zhHans), "显示检查器")
        XCTAssertEqual(title(shown: true, .zhHans), "隐藏检查器")
        XCTAssertEqual(title(shown: false, .zhHant), "顯示檢查器")
        XCTAssertEqual(title(shown: true, .zhHant), "隱藏檢查器")
        XCTAssertEqual(title(shown: false, .en), "Show Inspector")
        XCTAssertEqual(title(shown: true, .en), "Hide Inspector")

        // Video ▸ 显示简介 (⌘I) is another item; the two never share a name.
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            let viewInfo = LocalizedStrings.string(L.Library.viewInfo, language: language)
            XCTAssertNotEqual(title(shown: false, language), viewInfo, "\(language)")
            XCTAssertNotEqual(title(shown: true, language), viewInfo, "\(language)")
        }
        XCTAssertEqual(LocalizedStrings.string(L.Library.viewInfo, language: .zhHans), "显示简介")
    }

    func testFindSearchesTheTranscriptOnAVideosPageAndTheLibraryElsewhere() throws {
        XCTAssertNil(BrowsePage.library.findRequest, "In the library Find goes to the library's search field")

        let find = try XCTUnwrap(BrowsePage.player.findRequest, "On a video's page there is no library search")
        XCTAssertTrue(find.focusesSearch, "Find puts the cursor in the transcript's search field")
        XCTAssertNotEqual(BrowsePage.player.findRequest, find, "Pressing Find again is a new request")

        // Showing the inspector with the player's toggle opens the transcript, without taking focus.
        let show = try XCTUnwrap(BrowsePage.player.requestOnShowingInspector)
        XCTAssertFalse(show.focusesSearch)
        XCTAssertEqual(show.tab, .transcript)
        XCTAssertEqual(find.tab, .transcript)
        XCTAssertNil(BrowsePage.library.requestOnShowingInspector)
    }

    func testShowInfoOnAVideosPageOpensTheInformationTab() throws {
        // The player's inspector also holds the transcript; Show Info asks for its information.
        let info = try XCTUnwrap(BrowsePage.player.infoRequest)
        XCTAssertEqual(info.tab, .info)
        XCTAssertFalse(info.focusesSearch)
        XCTAssertNil(BrowsePage.library.infoRequest, "The library's inspector holds only the information")
    }

    func testOnlyAFocusRequestExpires() throws {
        // A Find made while the transcript is loading must not grab the cursor much later.
        XCTAssertEqual(try XCTUnwrap(BrowsePage.player.findRequest).lifetime, .seconds(2))
        XCTAssertNil(try XCTUnwrap(BrowsePage.player.requestOnShowingInspector).lifetime)
        XCTAssertNil(try XCTUnwrap(BrowsePage.player.infoRequest).lifetime)
    }

    // MARK: Restoration

    func testTheWindowStateSurvivesARoundTrip() throws {
        let saved = BrowseSceneState(
            destination: .tag("Music"), layout: .list, order: .title, showsInspector: true, openItemID: a
        )
        let restored = try XCTUnwrap(BrowseSceneState.decode(saved.encoded()))
        XCTAssertEqual(restored, saved)
        XCTAssertEqual(restored.browseLayout, .list)
        XCTAssertEqual(restored.browseOrder, .title)
        XCTAssertTrue(restored.showsInspector)
        XCTAssertEqual(restored.sidebarDestination(knownTags: ["Music"]), .tag("Music"))
        // An older state's player is still read, though the player window does not come back.
        XCTAssertEqual(restored.openItemID, a)
    }

    func testEveryDestinationComesBack() throws {
        let destinations: [LibraryWorkspaceModel.SidebarDestination] = [
            .home, .all, .active, .needsAttention, .completed, .pinned, .tag("Talks"),
        ]
        for destination in destinations {
            let saved = BrowseSceneState(
                destination: destination, layout: .grid, order: .recent, showsInspector: false, openItemID: nil
            )
            let restored = try XCTUnwrap(BrowseSceneState.decode(saved.encoded()))
            XCTAssertEqual(restored.sidebarDestination(knownTags: ["Talks"]), destination)
        }
    }

    func testAVideoFromACompletionNotificationWinsOverTheSavedWindowState() {
        // Clicked in Notification Center, which launched the app: that video is
        // shown, not the page or sidebar choice the window was quit with.
        XCTAssertTrue(BrowseSceneRestoration.yieldsToNotification(pendingItemID: a, exists: { $0 == self.a }))
        XCTAssertFalse(BrowseSceneRestoration.yieldsToNotification(pendingItemID: nil, exists: { _ in true }))
        // A video that is gone selects nothing, so the saved state comes back.
        XCTAssertFalse(BrowseSceneRestoration.yieldsToNotification(pendingItemID: a, exists: { _ in false }))
    }

    func testTheHomePageTakesNoSelectionFromTheWorkspace() {
        // An import, a restored selection or an options sheet selects a video;
        // on the home page no ring would show it, yet the Video menu would act on it.
        XCTAssertTrue(BrowseModel.showsHome(destination: .home, searchText: "", homeEnabled: true))
        XCTAssertTrue(BrowseModel.showsHome(destination: .home, searchText: "  ", homeEnabled: true))
        // A search from the home page shows the grid, which selects.
        XCTAssertFalse(BrowseModel.showsHome(destination: .home, searchText: "talk", homeEnabled: true))
        XCTAssertFalse(BrowseModel.showsHome(destination: .all, searchText: "", homeEnabled: true))
        XCTAssertFalse(BrowseModel.showsHome(destination: .home, searchText: "", homeEnabled: false))
    }

    func testAPageOverTheHomePageClosesWhenTheWorkspaceSelectsAnotherVideo() {
        // Kept open, the player would show one video while its information
        // pane, read from the workspace's selection, acts on another.
        XCTAssertEqual(BrowseModel.adoption(showsHome: true, pageIsOpen: true), .closePage)
        XCTAssertEqual(BrowseModel.adoption(showsHome: true, pageIsOpen: false), .ignore)
        XCTAssertEqual(BrowseModel.adoption(showsHome: false, pageIsOpen: true), .select)
        XCTAssertEqual(BrowseModel.adoption(showsHome: false, pageIsOpen: false), .select)
    }

    func testImportingOneVideoDoesNotCloseThePageInFront() {
        // Selecting it would close the video's page; the toast says it was imported.
        XCTAssertTrue(LibraryWorkspaceModel.selectsImportedVideo(importedCount: 1, page: .library))
        XCTAssertFalse(LibraryWorkspaceModel.selectsImportedVideo(importedCount: 1, page: .player))
        XCTAssertFalse(LibraryWorkspaceModel.selectsImportedVideo(importedCount: 1, page: .detail))
        XCTAssertFalse(LibraryWorkspaceModel.selectsImportedVideo(importedCount: 2, page: .library))
    }

    func testAVideoThatIsGoneFallsBackToTheLibrary() throws {
        let saved = BrowseSceneState(
            destination: .all, layout: .grid, order: .recent, showsInspector: false, openItemID: a, detailItemID: a
        )
        let restored = try XCTUnwrap(BrowseSceneState.decode(saved.encoded()))
        XCTAssertNil(restored.detailItem(exists: { _ in false }))
        XCTAssertEqual(restored.browseLayout, .grid, "The rest still comes back")
    }

    func testATagThatIsGoneFallsBackToAllVideos() throws {
        let saved = BrowseSceneState(
            destination: .tag("Old"), layout: .grid, order: .recent, showsInspector: false, openItemID: nil
        )
        let restored = try XCTUnwrap(BrowseSceneState.decode(saved.encoded()))
        XCTAssertEqual(restored.sidebarDestination(knownTags: ["New"]), .all)
        XCTAssertEqual(restored.sidebarDestination(knownTags: ["old"]), .tag("old"), "Tags ignore case")
        XCTAssertEqual(LibraryWorkspaceModel.SidebarDestination(restored.destination), .tag("Old"))
    }

    func testNothingSavedOrSomethingUnreadableRestoresNothing() {
        XCTAssertNil(BrowseSceneState.decode(""))
        XCTAssertNil(BrowseSceneState.decode("not json"))
        XCTAssertNil(BrowseSceneState.decode(#"{"layout":"grid"}"#))
    }

    func testTheHomePageHasNoGridListOrOrderToChange() {
        var availability = BrowseCommandAvailability.evaluate(
            selection: [], openItemID: nil, order: [a, b, c], facts: facts()
        )
        XCTAssertTrue(availability.canArrange(hasWindow: true))
        availability.showsHome = true
        XCTAssertFalse(availability.canArrange(hasWindow: true))
    }

    func testTheHomePageHasNoInspectorToToggle() throws {
        var availability = BrowseCommandAvailability.evaluate(
            selection: [], openItemID: nil, order: [a, b, c], facts: facts()
        )
        XCTAssertTrue(availability.canToggleInspector(hasWindow: true))
        XCTAssertFalse(availability.canToggleInspector(hasWindow: false))
        availability.showsHome = true
        XCTAssertFalse(availability.canToggleInspector(hasWindow: true), "Nothing to show it for on the home page")
        availability.showsHome = false
        availability.isHome = true
        XCTAssertFalse(availability.canToggleInspector(hasWindow: true),
                       "Search results from Home keep Home's toolbar, so no inspector either")
        let shell = try String(
            contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/Shell/BrowseShell.swift"), encoding: .utf8
        )
        XCTAssertTrue(shell.contains("get: { workspace.showInspector && !isHome }"),
                      "The inspector is hidden on the home page, its search results too, and comes back in the library")
        // Entering the home page, or clearing a search made from it, drops the
        // selection, videos and links alike, so no menu command acts on a card
        // that is not on screen.
        XCTAssertEqual(shell.components(separatedBy: "clearSelectionOnHome(browse)").count - 1, 2)
        XCTAssertTrue(shell.contains("browse.selection = []\n        adds.selected = []"))
    }

    func testANewWindowStartsOnTheHomePageOnlyWhileItIsOn() {
        XCTAssertEqual(BrowseSceneState.destinationWithoutSavedState(homeEnabled: true), .home)
        XCTAssertEqual(BrowseSceneState.destinationWithoutSavedState(homeEnabled: false), .all,
                       "Switched off, the window starts in All Videos as before")
    }

    func testASavedPlaceIsKeptInsteadOfTheHomePage() throws {
        let saved = BrowseSceneState(
            destination: .needsAttention, layout: .grid, order: .recent, showsInspector: false, openItemID: nil
        )
        let restored = try XCTUnwrap(BrowseSceneState.decode(saved.encoded()))
        XCTAssertEqual(restored.sidebarDestination(knownTags: [], homeEnabled: true), .needsAttention)
        XCTAssertEqual(restored.storedDestination(homeEnabled: true), .needsAttention)
    }

    /// The sidebar hides Needs Attention while it is empty, so a window that
    /// saved it does not come back to a page with no row.
    func testAnEmptyNeedsAttentionIsNotRestored() throws {
        let saved = BrowseSceneState(
            destination: .needsAttention, layout: .grid, order: .recent, showsInspector: false, openItemID: nil
        )
        let restored = try XCTUnwrap(BrowseSceneState.decode(saved.encoded()))
        XCTAssertEqual(restored.sidebarDestination(knownTags: [], homeEnabled: true, needsAttentionIsEmpty: true), .home)
        XCTAssertEqual(restored.sidebarDestination(knownTags: [], homeEnabled: false, needsAttentionIsEmpty: true), .all)
        XCTAssertEqual(restored.sidebarDestination(knownTags: [], homeEnabled: true, needsAttentionIsEmpty: false),
                       .needsAttention, "Something still waits: back where it was")

        // Only Needs Attention falls back for being empty.
        let pinned = try XCTUnwrap(BrowseSceneState.decode(BrowseSceneState(
            destination: .pinned, layout: .grid, order: .recent, showsInspector: false, openItemID: nil
        ).encoded()))
        XCTAssertEqual(pinned.sidebarDestination(knownTags: [], homeEnabled: true, needsAttentionIsEmpty: true), .pinned)

        let restoration = try String(
            contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/Shell/BrowseCommands.swift"), encoding: .utf8
        )
        XCTAssertEqual(
            // Links that could not be read count too, as the sidebar row and Home do.
            restoration.components(separatedBy: "needsAttentionIsEmpty: workspace.needsAttentionCount == 0").count - 1, 2,
            "Checked both when the library is already read and once it is"
        )
    }

    func testAHomePageSavedAndThenSwitchedOffFallsBackToAllVideos() throws {
        let saved = BrowseSceneState(
            destination: .home, layout: .grid, order: .recent, showsInspector: false, openItemID: nil
        )
        let restored = try XCTUnwrap(BrowseSceneState.decode(saved.encoded()))
        XCTAssertEqual(restored.sidebarDestination(knownTags: [], homeEnabled: false), .all)
        XCTAssertEqual(restored.storedDestination(homeEnabled: false), .all)
        XCTAssertEqual(restored.storedDestination(homeEnabled: true), .home)
    }

    /// A version before the home page has no `home` case: it reads a state that
    /// has one as unreadable, which is the same as nothing saved, and starts in
    /// All Videos. This version does the same with a destination a later one adds.
    func testAStateWithADestinationThisVersionDoesNotKnowIsNotRestored() {
        let saved = BrowseSceneState(
            destination: .home, layout: .grid, order: .recent, showsInspector: false, openItemID: nil
        ).encoded()
        XCTAssertTrue(saved.contains(#""home""#), "Stored under its own name")
        XCTAssertNil(BrowseSceneState.decode(saved.replacingOccurrences(of: #""home""#, with: #""forYou""#)))
        let old = BrowseSceneState(
            destination: .all, layout: .grid, order: .recent, showsInspector: false, openItemID: nil
        ).encoded()
        XCTAssertNotNil(BrowseSceneState.decode(old), "What an older version saved still reads")
    }

    func testALayoutALaterVersionAddedIsSkipped() throws {
        let saved = BrowseSceneState(
            destination: .pinned, layout: .grid, order: .added, showsInspector: true, openItemID: nil
        )
        let edited = saved.encoded()
            .replacingOccurrences(of: #""layout":"grid""#, with: #""layout":"columns""#)
        let restored = try XCTUnwrap(BrowseSceneState.decode(edited))
        XCTAssertNil(restored.browseLayout)
        XCTAssertEqual(restored.browseOrder, .added)
        XCTAssertEqual(restored.sidebarDestination(knownTags: []), .pinned)
    }

    // MARK: Shortcuts that also edit text

    func testATypedShortcutEditsTheTextBeingEdited() {
        XCTAssertTrue(TextEditing.givesKeysToText(editorIsEditable: true, eventType: .keyDown))
        XCTAssertFalse(TextEditing.givesKeysToText(editorIsEditable: false, eventType: .keyDown))
    }

    func testAMenuItemChosenWithTheMouseRunsItsCommand() {
        // Clicking Remove from Library while a note is being edited must not
        // delete part of the note instead.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp, .rightMouseUp] {
            XCTAssertFalse(TextEditing.givesKeysToText(editorIsEditable: true, eventType: type))
        }
    }

    // MARK: Playability

    func testAContainerThePlayerCannotOpenGoesToTheDefaultApp() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("commands-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["video.mkv", "video.webm"] {
            let url = folder.appendingPathComponent(name)
            try Data("not a video the system can open".utf8).write(to: url)
            let result = await EmbeddedPlayback.examine(url)
            XCTAssertEqual(result, .unavailable, name)
        }
    }

    func testAPlayableFileWithAnotherExtensionIsPlayedHere() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("commands-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("clip.qt")
        try await writeTwoFrames(to: url)
        let result = await EmbeddedPlayback.examine(url)
        XCTAssertEqual(result, .supported)
    }

    /// Two black H.264 frames in a QuickTime file.
    private func writeTwoFrames(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<2 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 160, 90, kCVPixelFormatType_32BGRA, nil, &buffer)
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(adaptor.append(
                try XCTUnwrap(buffer), withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10)
            ))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}
