import Foundation
import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// The main window's item actions: what is offered for one or several
/// videos, and which workspace call each one makes.
@MainActor
final class ItemActionsTests: XCTestCase {
    private let done = UUID()
    private let running = UUID()
    private let failed = UUID()
    private let queued = UUID()
    private let fixable = UUID()
    private let asking = UUID()
    private let paid = UUID()

    /// `done`: finished, pinned, with a file and a link. `running`: a
    /// download. `failed`: a task that failed and can run again. `queued`: not
    /// started yet. `fixable`: components must be updated, then retried.
    /// `asking`: stopped until the person says which subtitle to use. `paid`:
    /// resumed after a force quit, waiting for a yes before translating again.
    private func facts() -> BrowseItemActions.Facts {
        let done = done, running = running, failed = failed, queued = queued, fixable = fixable
        let asking = asking, paid = paid
        return BrowseItemActions.Facts(
            primaryAction: { id in
                switch id {
                case done: return .play
                case running: return .pause
                case failed: return .retry
                case queued: return .start
                case fixable: return .updateComponents
                case paid: return .continuePaid(.translation)
                default: return nil
                }
            },
            offersSecondaryRetry: { $0 == fixable },
            canCancel: { $0 == running || $0 == queued },
            hasEditableQueuedOptions: { $0 == queued },
            canReprocess: { $0 == done },
            hasFile: { $0 == done || $0 == fixable },
            hasSourceLink: { $0 == done },
            isPinned: { $0 == done },
            canTrash: { $0 != running && $0 != queued },
            asksSubtitleSource: { $0 == asking }
        )
    }

    private func actions(_ ids: [UUID]) -> BrowseItemActions {
        BrowseItemActions.evaluate(ids, facts: facts())
    }

    private func commands(_ entries: [BrowseItemEntry]) -> [BrowseItemCommand] { entries.map(\.command) }

    // MARK: One video

    func testAFinishedVideoOffersPlayReprocessAndEverythingAboutItsFiles() {
        let result = actions([done])
        XCTAssertEqual(commands(result.task), [.primary(.play), .reprocess])
        XCTAssertEqual(commands(result.file), [.showDetail, .showInfo, .unpin, .share, .copySourceLink, .revealInFinder],
                       "Its own page, then Finder's order; Export follows at the end of the same group")
        XCTAssertEqual(commands(result.removal), [.moveToTrash], "One way to delete a video")
        XCTAssertTrue(result.all.allSatisfy(\.isEnabled))
        XCTAssertTrue(result.all.allSatisfy { $0.targets == [done] })
    }

    func testARunningTaskCanBePausedAndCancelledButNotDeleted() {
        let result = actions([running])
        XCTAssertEqual(commands(result.task), [.primary(.pause), .cancel])
        XCTAssertEqual(result.entry(.revealInFinder)?.isEnabled, false, "No file yet")
        XCTAssertNil(result.entry(.copySourceLink))
        XCTAssertEqual(result.entry(.pin)?.isEnabled, true)
        XCTAssertEqual(result.entry(.moveToTrash)?.isEnabled, false,
                       "Cancel first; deleting stays visible, and files a task writes to never go to the Trash")
        XCTAssertEqual(result.entry(.moveToTrash)?.calls, [])
    }

    func testAQueuedTaskStartsAndChangesItsOptionsInsteadOfReprocessing() {
        let result = actions([queued])
        XCTAssertEqual(commands(result.task), [.primary(.start), .cancel, .changeOptions])
        XCTAssertNil(result.entry(.reprocess))
    }

    func testRetryIsOneCommandWhetherItIsTheMainActionOrFollowsAFix() {
        XCTAssertEqual(commands(actions([failed]).task), [.retry], "Not offered twice")
        XCTAssertEqual(commands(actions([fixable]).task), [.primary(.updateComponents), .retry])
        XCTAssertEqual(actions([fixable]).primary?.command, .primary(.updateComponents))
        XCTAssertNil(actions([failed]).primary)
    }

    func testATaskThatAsksWhichSubtitleOffersBothAnswersFirst() {
        let result = actions([asking])
        XCTAssertEqual(Array(commands(result.task).prefix(2)), [.useOwnSubtitles, .translateWithAI])
        XCTAssertEqual(result.entry(.useOwnSubtitles)?.calls, [.chooseSubtitle(.platform, asking)])
        XCTAssertEqual(result.entry(.translateWithAI)?.calls, [.chooseSubtitle(.ai, asking)])
        XCTAssertNil(result.entry(.retry), "Answered by choosing, not retried")
        XCTAssertNil(actions([asking, done]).entry(.useOwnSubtitles), "One video's question")
        XCTAssertNil(actions([done]).entry(.useOwnSubtitles), "Nothing to ask")

        let localizer = Localizer(language: .zhHans)
        XCTAssertEqual(BrowseItemCommand.useOwnSubtitles.title(localizer: localizer), "用自带字幕")
        XCTAssertEqual(BrowseItemCommand.translateWithAI.title(localizer: localizer), "用 AI 翻译")
        let english = Localizer(language: .en)
        XCTAssertEqual(BrowseItemCommand.useOwnSubtitles.title(localizer: english), "Use the Video’s Subtitles")
        XCTAssertEqual(BrowseItemCommand.translateWithAI.title(localizer: english), "Translate with AI")
    }

    /// Retry would pay again just like Continue, without saying so: the one button
    /// names the step it continues.
    func testAPaidStepThatWaitsForAYesHasNoRetry() {
        let result = actions([paid])
        XCTAssertEqual(commands(result.task), [.primary(.continuePaid(.translation))])
        XCTAssertNil(result.entry(.retry))
        XCTAssertEqual(result.primary?.calls, [.perform(.continuePaid(.translation), paid)])
        XCTAssertEqual(
            BrowseItemCommand.primary(.continuePaid(.translation)).title(localizer: Localizer(language: .zhHans)),
            "继续翻译"
        )
        XCTAssertEqual(actions([paid, failed]).entry(.retry)?.targets, [failed], "Several: not retried either")
    }

    /// 12-16 D1: a click on a card plays, so one video's menus open its page
    /// (查看详情), except on that page or the player, where it is in front.
    func testOneVideoOffersItsOwnPageUnlessThatPageIsOpen() {
        let done = done
        for id in [done, running, failed, queued, fixable, asking, paid] {
            XCTAssertEqual(actions([id]).file.first?.command, .showDetail, "Every video has its page")
        }
        XCTAssertEqual(actions([done]).entry(.showDetail)?.calls, [.showDetail(done)])

        var onItsPage = facts()
        onItsPage.pageIsOpen = { $0 == done }
        XCTAssertNil(BrowseItemActions.evaluate([done], facts: onItsPage).entry(.showDetail))
        XCTAssertEqual(BrowseItemActions.evaluate([failed], facts: onItsPage).entry(.showDetail)?.targets, [failed],
                       "Another video's page can still open")

        let shown = BrowseItemMenu.groups(actions([done]))
        XCTAssertEqual(shown[1].first?.command, .showDetail, "First in the context menu's information group")
        XCTAssertEqual(BrowseItemCommand.showDetail.title(localizer: Localizer(language: .zhHans)), "查看详情")
        XCTAssertEqual(BrowseItemCommand.showDetail.title(localizer: Localizer(language: .zhHant)), "查看詳情")
        XCTAssertEqual(BrowseItemCommand.showDetail.title(localizer: Localizer(language: .en)), "View Details")
    }

    /// The home page's large picture no longer has From Beginning or Pin
    /// buttons (12-16): its "…" and context menu offer both.
    func testTheMenuOffersFromBeginningAndPinWhereAVideoWasLeft() {
        let done = done
        var resumable = facts()
        resumable.hasSavedPosition = { $0 == done }
        resumable.isPinned = { _ in false }
        let shown = BrowseItemMenu.groups(BrowseItemActions.evaluate([done], facts: resumable)).flatMap { $0 }.map(\.command)
        XCTAssertEqual(Array(shown.prefix(2)), [.primary(.play), .playFromBeginning])
        XCTAssertTrue(shown.contains(.pin))
        XCTAssertTrue(BrowseItemMenu.groups(actions([done])).flatMap { $0 }.contains { $0.command == .unpin })
        XCTAssertFalse(BrowseItemMenu.groups(actions([done])).flatMap { $0 }.contains { $0.command == .playFromBeginning },
                       "Nothing to start again from")
    }

    func testEveryActionOfTheOldWindowIsStillOffered() {
        // The old list's context menu, detail and inspector together offered
        // these; each one must be reachable from some video's menu.
        let offered = [done, running, failed, queued, fixable].flatMap { commands(actions([$0]).all) }
        let expected: [BrowseItemCommand] = [
            .primary(.start), .primary(.pause), .primary(.updateComponents), .primary(.play),
            .retry, .cancel, .changeOptions, .reprocess, .showInfo,
            .revealInFinder, .copySourceLink, .pin, .unpin, .moveToTrash,
        ]
        for command in expected {
            XCTAssertTrue(offered.contains(command), "\(command) is missing")
        }
    }

    // MARK: Several videos

    func testSeveralVideosGetTheCommandsThatMakeSenseTogether() {
        let result = actions([done, running, failed, queued, fixable])
        XCTAssertEqual(commands(result.task), [.retry, .cancel])
        XCTAssertEqual(result.entry(.retry)?.targets, [failed, fixable])
        XCTAssertEqual(result.entry(.cancel)?.targets, [running, queued])
        XCTAssertNil(result.primary, "One video's main action is not repeated for others")
        for single: BrowseItemCommand in [.changeOptions, .reprocess, .copySourceLink, .showDetail, .showInfo] {
            XCTAssertNil(result.entry(single), "\(single) acts on one video")
        }
    }

    func testPinningAndTrashingActOnTheVideosTheyApplyTo() {
        let result = actions([done, running, failed])
        XCTAssertEqual(result.entry(.pin)?.targets, [running, failed])
        XCTAssertEqual(result.entry(.unpin)?.targets, [done])
        XCTAssertEqual(result.entry(.moveToTrash)?.targets, [done, failed])
        XCTAssertEqual(result.entry(.moveToTrash)?.isEnabled, true)
        XCTAssertEqual(result.entry(.revealInFinder)?.targets, [done, running, failed])
        XCTAssertEqual(result.entry(.revealInFinder)?.isEnabled, true)
    }

    func testSeveralRunningTasksCannotBeDeleted() {
        let result = actions([running, queued])
        XCTAssertEqual(result.entry(.moveToTrash)?.isEnabled, false)
        XCTAssertEqual(result.entry(.moveToTrash)?.targets, [])
        XCTAssertEqual(result.entry(.revealInFinder)?.isEnabled, false, "Neither has a file")
        XCTAssertNil(result.entry(.retry))
    }

    func testNothingSelectedOffersNothing() {
        XCTAssertEqual(actions([]), BrowseItemActions())
    }

    // MARK: Routes

    func testEachCommandMakesTheRightWorkspaceCall() {
        let a = done, b = failed
        func calls(_ command: BrowseItemCommand, _ targets: [UUID]) -> [BrowseItemCall] {
            BrowseItemEntry(command: command, targets: targets).calls
        }
        XCTAssertEqual(calls(.primary(.play), [a]), [.open(a)], "Playing opens the full page")
        XCTAssertEqual(calls(.primary(.pause), [a]), [.perform(.pause, a)])
        XCTAssertEqual(calls(.primary(.login), [a]), [.perform(.login, a)])
        XCTAssertEqual(calls(.primary(.updateComponents), [a]), [.perform(.updateComponents, a)])
        XCTAssertEqual(calls(.primary(.locateFile), [a]), [.perform(.locateFile, a)])
        XCTAssertEqual(calls(.retry, [a, b]), [.perform(.retry, a), .perform(.retry, b)])
        XCTAssertEqual(calls(.cancel, [a, b]), [.cancelTask(a), .cancelTask(b)])
        XCTAssertEqual(calls(.changeOptions, [a]), [.showQueuedOptions(a)])
        XCTAssertEqual(calls(.reprocess, [a]), [.showReprocessOptions(a)])
        XCTAssertEqual(calls(.showDetail, [a]), [.showDetail(a)])
        XCTAssertEqual(calls(.showInfo, [a]), [.showInformation(a)])
        XCTAssertEqual(calls(.revealInFinder, [a]), [.revealInFinder(a)], "One video explains a missing file")
        XCTAssertEqual(calls(.revealInFinder, [a, b]), [.revealFiles([a, b])])
        XCTAssertEqual(calls(.copySourceLink, [a]), [.copySourceLink(a)])
        XCTAssertEqual(calls(.pin, [a, b]), [.setPinned(true, [a, b])])
        XCTAssertEqual(calls(.unpin, [a]), [.setPinned(false, [a])])
        XCTAssertEqual(calls(.moveToTrash, [a, b]), [.confirmTrash([a, b])], "The window asks first")
    }

    func testADisabledOrEmptyEntryDoesNothing() {
        XCTAssertEqual(BrowseItemEntry(command: .moveToTrash, targets: [done], isEnabled: false).calls, [])
        XCTAssertEqual(BrowseItemEntry(command: .moveToTrash, targets: []).calls, [])
    }

    func testTheOfferedEntriesRouteToTheirOwnVideos() {
        let result = actions([done, running, failed])
        XCTAssertEqual(result.entry(.moveToTrash)?.calls, [.confirmTrash([done, failed])])
        XCTAssertEqual(actions([fixable]).entry(.retry)?.calls, [.perform(.retry, fixable)])
        XCTAssertEqual(actions([running]).entry(.cancel)?.calls, [.cancelTask(running)])
    }

    /// HIG: a context menu offers what can be done now. Disabled entries and an Export
    /// submenu with nothing to make are left out; the Video menu keeps them, disabled.
    func testTheContextMenuLeavesOutWhatCannotBeUsed() {
        let shown = BrowseItemMenu.groups(actions([running])).flatMap { $0 }.map(\.command)
        XCTAssertFalse(shown.contains(.revealInFinder), "No file yet")
        XCTAssertFalse(shown.contains(.moveToTrash), "Cancel first")
        XCTAssertTrue(shown.contains(.cancel))
        XCTAssertTrue(BrowseItemMenu.groups(actions([running, queued])).flatMap { $0 }.allSatisfy(\.isEnabled))

        var withExport = actions([done])
        withExport.export = [
            BrowseItemEntry(command: .exportSubtitleFile, targets: [done], isEnabled: false),
            BrowseItemEntry(command: .exportBurnedVideo, targets: [done], isEnabled: false),
        ]
        XCTAssertFalse(BrowseItemMenu.groups(withExport).flatMap { $0 }.contains { $0.command == .exportSubtitleFile })
        withExport.export[0].isEnabled = true
        let groups = BrowseItemMenu.groups(withExport)
        XCTAssertEqual(groups.count, 3, "Task, files with Export at their end, removal")
        XCTAssertEqual(groups[1].suffix(2).map(\.command), [.exportSubtitleFile, .exportBurnedVideo],
                       "The submenu shows both, the one that cannot be made disabled")
    }

    func testShowInFinderIsNotOfferedTwice() {
        var known = self.facts()
        let revealing = UUID()
        let primary = known.primaryAction
        known.primaryAction = { $0 == revealing ? .revealInFinder : primary($0) }
        known.hasFile = { _ in true }
        let result = BrowseItemActions.evaluate([revealing], facts: known)
        XCTAssertEqual(result.all.filter { $0.command == .revealInFinder || $0.command == .primary(.revealInFinder) }.count, 1)
        XCTAssertEqual(result.primary?.command, .primary(.revealInFinder))
    }

    /// Every command a context menu offers has its item in the menu bar, because a
    /// context menu has no keyboard way in on the Mac.
    func testEveryContextMenuCommandIsInTheMenuBar() throws {
        let video = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate/Shell/BrowseCommands.swift"))
        let offered = [done, running, failed, queued, fixable, asking, paid].flatMap { commands(actions([$0]).all) }
        for command in Set(offered.map { "\($0)" }) {
            let expected: String
            switch command {
            case _ where command.hasPrefix("primary"): expected = "VideoMenuTaskSlot.resolve"
            case "useOwnSubtitles": expected = "actions.entry(.useOwnSubtitles)"
            case "translateWithAI": expected = "actions.entry(.translateWithAI)"
            case "playFromBeginning": expected = "L.Library.playFromBeginning"
            case "retry": expected = "taskItem(.retry"
            case "cancel": expected = "taskItem(.cancel"
            case "changeOptions": expected = "taskItem(.changeOptions"
            case "reprocess": expected = "taskItem(.reprocess"
            case "showDetail": expected = "L.Library.viewDetails"
            case "showInfo": expected = "L.Library.viewInfo"
            case "share": expected = "L.Library.shareEllipsis"
            case "revealInFinder": expected = "L.Library.revealInFinder"
            case "copySourceLink": expected = "L.Library.copySourceLink"
            case "pin", "unpin": expected = "L.Library.unpin : L.Library.pin"
            case "moveToTrash": expected = "L.Library.moveToTrashEllipsis"
            default: expected = "L.Export.menu"
            }
            XCTAssertTrue(video.contains(expected), "\(command) has no menu bar item")
        }
    }

    func testTitlesComeFromTheSharedStrings() {
        let localizer = Localizer(language: .zhHans)
        XCTAssertEqual(BrowseItemCommand.retry.title(localizer: localizer), "重试")
        XCTAssertEqual(BrowseItemCommand.moveToTrash.title(localizer: localizer), "移到废纸篓…")
        XCTAssertEqual(
            BrowseItemCommand.primary(.updateComponents).title(localizer: localizer),
            LibraryDisplay.actionTitle(.updateComponents, localizer: localizer)
        )
    }
}

/// The library page's single empty state.
final class EmptyStateTests: XCTestCase {
    private func decide(
        isLoaded: Bool = true,
        hasCards: Bool = false,
        search: String = "",
        destination: LibraryWorkspaceModel.SidebarDestination = .all,
        isLibraryEmpty: Bool = true,
        problem: LibraryWorkspaceModel.AccessProblem? = nil,
        unreadable: Int = 0,
        subtitleStatus: SubtitleSearchIndex.Status = .complete
    ) -> BrowseEmptyState? {
        BrowseEmptyState.decide(
            isLoaded: isLoaded, hasCards: hasCards, searchText: search, destination: destination,
            isLibraryEmpty: isLibraryEmpty, accessProblem: problem, unreadableItemCount: unreadable,
            subtitleSearchStatus: subtitleStatus
        )
    }

    func testNothingIsShownBeforeTheLibraryIsReadOrWhileThereAreCards() {
        XCTAssertNil(decide(isLoaded: false))
        XCTAssertNil(decide(hasCards: true, search: "x", isLibraryEmpty: false))
    }

    func testAnEmptyLibraryInvitesTheFirstDownload() {
        XCTAssertEqual(decide(), .emptyLibrary)
    }

    func testASearchWithoutMatchesSaysSoWhateverTheFilter() {
        XCTAssertEqual(decide(search: "  cats ", destination: .pinned, isLibraryEmpty: false), .search("cats"))
        XCTAssertEqual(decide(search: "cats"), .search("cats"), "Also in an empty library")
        XCTAssertEqual(decide(search: "   ", isLibraryEmpty: false), .filter(.all), "Spaces are no search")
    }

    func testSearchOverlayDistinguishesPendingFailedAndConfirmedEmpty() {
        XCTAssertNil(decide(hasCards: true, search: "title", isLibraryEmpty: false, subtitleStatus: .searching))
        XCTAssertEqual(decide(search: "  words  ", isLibraryEmpty: false, subtitleStatus: .searching), .searching("words"))
        XCTAssertEqual(decide(search: "words", isLibraryEmpty: false, subtitleStatus: .incomplete), .incompleteSearch)
        XCTAssertEqual(decide(search: "words", isLibraryEmpty: false, subtitleStatus: .complete), .search("words"))
        XCTAssertEqual(decide(search: " \n", isLibraryEmpty: false, subtitleStatus: .searching), .filter(.all))
        XCTAssertEqual(decide(search: "words", problem: .unreadable, subtitleStatus: .searching), .cannotOpen(.unreadable))
    }

    func testIncompleteSearchKeepsRealCardsAndOffersRetryOutsideTheOverlay() {
        XCTAssertNil(decide(hasCards: true, search: "words", isLibraryEmpty: false, subtitleStatus: .incomplete))
        XCTAssertTrue(BrowseEmptyState.showsIncompleteSearchNotice(hasCards: true, status: .incomplete))
        XCTAssertFalse(BrowseEmptyState.showsIncompleteSearchNotice(hasCards: true, status: .searching))
        XCTAssertFalse(BrowseEmptyState.showsIncompleteSearchNotice(hasCards: false, status: .incomplete),
                       "Without cards the retry stays in the single incomplete-search view.")
    }

    func testAFilterWithoutMatchesOffersAllVideos() {
        let state = decide(destination: .tag("music"), isLibraryEmpty: false)
        XCTAssertEqual(state, .filter(.tag("music")))
        XCTAssertEqual(state?.offersShowAll, true)
        XCTAssertEqual(decide(destination: .all, isLibraryEmpty: false)?.offersShowAll, false)
        XCTAssertEqual(decide(destination: .home, isLibraryEmpty: false)?.offersShowAll, false, "Home shows all videos")
        XCTAssertEqual(BrowseEmptyState.emptyLibrary.offersShowAll, false)
    }

    func testALibraryThatCannotBeReadIsNeverShownAsEmpty() {
        XCTAssertEqual(decide(problem: .newerVersion), .cannotOpen(.newerVersion))
        XCTAssertEqual(decide(problem: .unreadable, unreadable: 3), .cannotOpen(.unreadable))
        XCTAssertEqual(decide(unreadable: 3), .unreadable(count: 3))
    }
}

/// The agreed words: 字幕压进画面, 字幕文件, 本机识别, 云端识别, 下载组件.
final class WordingTests: XCTestCase {
    private func hans(_ key: String) -> String { LocalizedStrings.string(key, language: .zhHans) }

    func testTheAddChoicesAndTheInspectorUseTheAgreedTerms() {
        XCTAssertEqual(hans(L.Add.burnIn), "字幕压进画面")
        XCTAssertEqual(hans(L.Add.subtitleFile), "字幕文件")
        XCTAssertTrue(hans(BrowseWording.subtitleOutcomeKey(.burnIn)).contains("字幕压进画面"))
        XCTAssertTrue(hans(BrowseWording.subtitleOutcomeKey(.burnOriginal)).contains("字幕压进画面"))
        XCTAssertTrue(hans(BrowseWording.subtitleOutcomeKey(.srtOnly)).contains("字幕文件"))
        // The choice names the action (字幕压进画面); the file it makes is the result.
        XCTAssertEqual(hans(L.Library.artifactRenderedVideo), "压好字幕的视频")
        XCTAssertTrue(hans(L.Export.artifact).hasPrefix(hans(L.Library.artifactRenderedVideo)))
        XCTAssertTrue(hans(L.Library.artifactSourceSubtitle).contains("字幕文件"))
        XCTAssertTrue(hans(L.Library.artifactTranslatedSubtitle).contains("字幕文件"))
        XCTAssertTrue(hans(L.Library.burning).contains("压进画面"))
        XCTAssertTrue(hans(L.Library.reprocessBurn).contains("压进画面"))
    }

    func testRecognitionAndComponentsUseTheAgreedTerms() {
        XCTAssertTrue(hans(L.Library.enableLocalRecognition).contains("本机识别"))
        XCTAssertTrue(hans(L.Library.setUpLocalRecognition).contains("本机识别"))
        XCTAssertTrue(hans(L.Download.recognitionLocal).contains("本机识别"))
        XCTAssertTrue(hans(L.Library.configureCloudRecognition).contains("云端识别"))
        XCTAssertTrue(hans(L.Library.setUpCloudRecognition).contains("云端识别"))
        XCTAssertTrue(hans(L.Library.cloudRecognitionUnavailable).contains("云端识别"))
        XCTAssertTrue(hans(L.Download.recognitionCloud).contains("云端识别"))
        XCTAssertTrue(hans(L.Download.actionCheckComponents).contains("下载组件"))
    }

    func testTheNewWindowsStringsDropTheOldTerms() {
        let keys = [
            L.Add.burnIn, L.Add.burnInDetail, L.Add.subtitleFile, L.Add.subtitleFileDetail,
            L.Library.burning, L.Library.reprocessBurn, L.Library.enableLocalRecognition,
            L.Library.setUpLocalRecognition, L.Library.setUpCloudRecognition, L.Library.configureCloudRecognition,
            L.Library.cloudRecognitionUnavailable, L.Library.cloudRecognitionUnavailableDetail,
            L.Library.localRecognitionUnavailable, L.Library.localRecognitionUnavailableDetail,
            L.Download.actionCheckComponents, L.Library.artifactRenderedVideo,
            L.Library.artifactSourceSubtitle, L.Library.artifactTranslatedSubtitle,
            // A partly failed task's card reads "视频已下载，字幕压进画面失败：…".
            L.Queue.partialSubtitleFailed, L.Queue.phaseBurn,
        ] + ChineseSubtitleMode.allCases.map(BrowseWording.subtitleOutcomeKey)
        for key in keys {
            for old in ["嵌入", "烧录", "本地识别", "字幕识别", "检查组件"] {
                XCTAssertFalse(hans(key).contains(old), "\(key): \(hans(key))")
            }
        }
        let partial = LocalizedStrings.format(
            L.Queue.partialSubtitleFailed, language: .zhHans, [hans(L.Queue.phaseBurn), "超时"]
        )
        XCTAssertEqual(partial, "视频已下载，字幕压进画面失败：超时")
        let traditional = LocalizedStrings.format(
            L.Queue.partialSubtitleFailed, language: .zhHant,
            [LocalizedStrings.string(L.Queue.phaseBurn, language: .zhHant), "逾時"]
        )
        XCTAssertFalse(traditional.contains("燒錄"), traditional)
        XCTAssertTrue(traditional.contains("壓進畫面"), traditional)
    }

    func testTraditionalChineseAndEnglishFollow() {
        func hant(_ key: String) -> String { LocalizedStrings.string(key, language: .zhHant) }
        func en(_ key: String) -> String { LocalizedStrings.string(key, language: .en) }
        XCTAssertTrue(hant(BrowseWording.subtitleOutcomeKey(.burnIn)).contains("字幕壓進畫面"))
        XCTAssertTrue(hant(L.Library.enableLocalRecognition).contains("本機辨識"))
        XCTAssertTrue(hant(L.Download.actionCheckComponents).contains("下載元件"))
        XCTAssertTrue(en(L.Download.actionCheckComponents).contains("Download Components"))
        XCTAssertTrue(en(BrowseWording.subtitleOutcomeKey(.burnIn)).lowercased().contains("burned in"))
    }

    func testTheNewMenuTitlesAreInOneLanguage() {
        // System menus once showed half-translated titles such as
        // "Show检查器"; every title the new menus show comes from the tables.
        let keys = [
            L.Library.showInfo, L.Library.hideInfo, L.Subtitles.showTranscript, L.Subtitles.hideTranscript,
            L.Library.showInspector, L.Library.hideInspector,
            L.Library.showActivity, L.Library.viewInfo, L.Library.viewDetails,
            L.Library.menuVideo, L.Library.viewAsGrid, L.Library.viewAsList, L.Library.goBack,
            L.Library.openItem, L.Library.largerCovers, L.Library.smallerCovers, L.Library.showAllVideos,
        ]
        for key in keys {
            XCTAssertNil(hans(key).range(of: "[A-Za-z]", options: .regularExpression), "\(key): \(hans(key))")
            XCTAssertNil(
                LocalizedStrings.string(key, language: .en).range(of: "\\p{Han}", options: .regularExpression),
                key
            )
        }
    }
}

/// What VoiceOver hears about covers, rows and the activity button.
@MainActor
final class BrowseAccessibilityTests: XCTestCase {
    private func card(
        activity: ItemCard.Activity? = nil, failure: Moongate.Failure? = nil, pinned: Bool = false
    ) -> ItemCard {
        ItemCard(
            id: UUID(), title: "A Video", coverURL: nil,
            status: LibraryStatusLine(text: "Downloading", symbol: "", tone: .active),
            activity: activity, failure: failure, isPinned: pinned, site: "",
            addedAt: Date(timeIntervalSince1970: 0)
        )
    }

    func testACoverSaysItsTitleStateProgressAndPin() {
        let localizer = Localizer(language: .en)
        let working = card(activity: .init(progress: 0.456, isPaused: false, detail: "2 min left"), pinned: true)
        XCTAssertEqual(BrowseAccessibility.coverLabel(working), "A Video")
        XCTAssertEqual(
            BrowseAccessibility.coverValue(working, localizer: localizer),
            "Downloading, 46%, 2 min left, \(localizer.t(L.Library.alreadyPinned))"
        )
    }

    func testAFailedCoverSaysWhatWentWrong() {
        let localizer = Localizer(language: .en)
        let failure = Failure(kind: .network, message: "No connection", action: .retry)
        // The status word the cover shows, then the sentence about it.
        XCTAssertEqual(
            BrowseAccessibility.coverValue(card(failure: failure), localizer: localizer), "Downloading, No connection"
        )
        let paused = card(activity: .init(progress: 0.5, isPaused: true, detail: ""))
        XCTAssertEqual(BrowseAccessibility.coverValue(paused, localizer: localizer), "Downloading",
                       "A paused task's progress is not read as moving")
    }

    func testTheActivityButtonSaysHowManyRunAndHowFar() {
        let localizer = Localizer(language: .en)
        XCTAssertEqual(BrowseAccessibility.activityValue(running: 0, progress: nil, localizer: localizer), "")
        XCTAssertEqual(
            BrowseAccessibility.activityValue(running: 2, progress: 0.25, localizer: localizer),
            "\(localizer.t(L.Library.activityRunning, 2)), 25%"
        )
        XCTAssertEqual(
            BrowseAccessibility.activityValue(running: 1, progress: nil, localizer: localizer),
            localizer.t(L.Library.activityRunning, 1)
        )
    }
}

/// The two pieces of custom glass under the accessibility settings.
final class FeedbackLookTests: XCTestCase {
    func testGlassMorphsByDefault() {
        let look = FeedbackLook()
        XCTAssertTrue(look.usesGlass)
        XCTAssertTrue(look.morphs)
        XCTAssertFalse(look.showsBorder)
        XCTAssertEqual(look.animation, .smooth(duration: 0.3))
    }

    func testReduceTransparencyGetsASolidPlateWithAnEdge() {
        let look = FeedbackLook(reduceTransparency: true)
        XCTAssertFalse(look.usesGlass)
        XCTAssertFalse(look.morphs)
        XCTAssertTrue(look.showsBorder)
    }

    func testReduceMotionFadesInsteadOfMorphing() {
        let look = FeedbackLook(reduceMotion: true)
        XCTAssertTrue(look.usesGlass)
        XCTAssertFalse(look.morphs, "No glass morph")
        XCTAssertEqual(look.animation, .easeInOut(duration: 0.2), "A short fade still plays")
        XCTAssertEqual(FeedbackLook(reduceTransparency: true, reduceMotion: true).animation, .easeInOut(duration: 0.2))
    }

    func testIncreaseContrastStrengthensTheEdge() {
        let look = FeedbackLook(increasedContrast: true)
        XCTAssertTrue(look.showsBorder)
        XCTAssertGreaterThan(look.borderWidth, FeedbackLook(reduceTransparency: true).borderWidth)
    }
}
