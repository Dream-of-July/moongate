import Foundation
import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// TV2: a video's own page, the way to it and back, and what it shows.
@MainActor
final class DetailPageTests: XCTestCase {
    private let a = UUID()
    private let b = UUID()

    // MARK: Routing

    func testAHomeCardOpensTheVideosPageAndBackGoesToTheLibrary() {
        var navigation = BrowseNavigation()
        navigation.showDetail(a)
        XCTAssertEqual(navigation.path, [.detail])
        XCTAssertEqual(navigation.page, .detail)
        XCTAssertEqual(navigation.openItemID, a)

        navigation.goBack()
        XCTAssertEqual(navigation.path, [])
        XCTAssertEqual(navigation.page, .library)
        XCTAssertNil(navigation.openItemID)
        XCTAssertEqual(navigation.detailItemID, a, "Kept, so a leaving page does not go blank")
        navigation.goBack()
        XCTAssertEqual(navigation.path, [], "Nothing further back")
    }

    func testTheMainWindowHasNoPlayerPageAndAnotherVideoKeepsThePath() throws {
        // Videos play in their own window; the main window only pushes a video's page.
        let source = try self.source("Presentation/BrowseNavigation.swift")
        XCTAssertFalse(source.contains("case player"), "No pushed player route any more")
        XCTAssertFalse(source.contains("showPlayer"))

        var navigation = BrowseNavigation()
        navigation.showDetail(a)
        XCTAssertEqual(navigation.path, [.detail])
        navigation.showDetail(b)
        XCTAssertEqual(navigation.path, [.detail], "Another video changes the page's content, not the stack")
        XCTAssertEqual(navigation.openItemID, b)
    }

    func testAPageAboutAVideoThatLeftTheLibraryCloses() {
        var navigation = BrowseNavigation()
        navigation.showDetail(a)
        navigation.closePages(keeping: { $0 != self.a })
        XCTAssertEqual(navigation.path, [], "Its page goes")

        navigation.showDetail(a)
        navigation.closePages(keeping: { $0 == self.a })
        XCTAssertEqual(navigation.path, [.detail], "A video still there stays open")
    }

    func testTheWindowBringsBackTheVideosPage() throws {
        var navigation = BrowseNavigation()
        navigation.showDetail(a)
        XCTAssertEqual(navigation.openDetailItemID, a)
        navigation.goBack()
        XCTAssertNil(navigation.openDetailItemID, "The page is closed")

        let saved = BrowseSceneState(
            destination: .home, layout: .grid, order: .recent, showsInspector: false,
            openItemID: nil, detailItemID: a
        )
        let restored = try XCTUnwrap(BrowseSceneState.decode(saved.encoded()))
        XCTAssertEqual(restored, saved)
        XCTAssertEqual(restored.detailItem(exists: { $0 == self.a }), a)
        XCTAssertNil(restored.detailItem(exists: { _ in false }), "A video that is gone opens nothing")
    }

    func testAStateWithoutTheVideosPageStillReadsBothWays() throws {
        // Saved before TV2: no detail key, and the player that was open then.
        let old = #"{"destination":{"all":{}},"layout":"grid","order":"recent","showsInspector":false,"openItemID":"\#(a.uuidString)"}"#
        let restored = try XCTUnwrap(BrowseSceneState.decode(old))
        XCTAssertNil(restored.detailItemID)
        XCTAssertEqual(restored.openItemID, a, "Still read, so the rest of the state is not lost")
        XCTAssertNil(restored.detailItem(exists: { _ in true }), "Nothing to bring back in the main window")
        // Saved now without a video's page: the key is left out, so the file is what an older version wrote.
        let plain = BrowseSceneState(destination: .all, layout: .grid, order: .recent, showsInspector: false, openItemID: nil)
        XCTAssertFalse(plain.encoded().contains("detailItemID"))
    }

    func testThePlayerIsNotBroughtBackAtLaunch() throws {
        // The player window opens when something plays; restoring the main
        // window never plays a video.
        let commands = try source("Shell/BrowseCommands.swift")
        XCTAssertTrue(commands.contains("openItemID: nil,\n            detailItemID: browse.navigation.openDetailItemID"))
        XCTAssertFalse(commands.contains("startsPlayback"))
        let app = try source("App.swift")
        XCTAssertTrue(app.contains(".restorationBehavior(.disabled)\n        .defaultLaunchBehavior(.suppressed)"))
    }

    // MARK: Commands on a video's page

    func testAVideosPageActsOnItsVideoLikeTheLibraryDoes() {
        let facts = BrowseCommandAvailability.Facts(
            exists: { _ in true }, isPinned: { _ in false }, hasFile: { _ in true }, hasSourceLink: { _ in true }
        )
        var detail = BrowseCommandAvailability.evaluate(
            selection: [a], openItemID: a, page: .detail, order: [a, b], facts: facts
        )
        XCTAssertEqual(detail.targets, [a])
        XCTAssertTrue(detail.canOpen, "⌘↓ plays the page's video")
        XCTAssertTrue(detail.canGoBack)
        XCTAssertTrue(detail.canShowActivity, "Its toolbar has the task ring")
        XCTAssertFalse(detail.canArrange(hasWindow: true))
        XCTAssertFalse(detail.canQuickLook)
        detail.showsHome = true
        XCTAssertTrue(detail.canToggleInspector(hasWindow: true), "Show Info works on a page opened from Home")

        let player = BrowseCommandAvailability.evaluate(selection: [a], openItemID: a, order: [a, b], facts: facts)
        XCTAssertEqual(player.page, .player, "Without a page, an open video is the player, as before")
        XCTAssertFalse(player.canOpen)
        XCTAssertFalse(player.canShowActivity)
    }

    func testAVideosPageHasTheLibrarysInspectorAndNothingToFind() {
        XCTAssertEqual(BrowsePage.detail.inspectorToggle(isShown: false), BrowsePage.library.inspectorToggle(isShown: false))
        XCTAssertNil(BrowsePage.detail.findRequest)
        XCTAssertNil(BrowsePage.detail.infoRequest)
        XCTAssertNil(BrowsePage.detail.requestOnShowingInspector)
        let actions = BrowseItemActions(task: [BrowseItemEntry(command: .playFromBeginning, targets: [a])])
        XCTAssertEqual(PlayFromBeginningTarget.resolve(page: .detail, hasPlayer: false, actions: actions), .item(a))
    }

    // MARK: Main button

    private func card(
        status: LibraryStatusLine = LibraryStatusLine(text: "", symbol: "", tone: .normal, isComplete: true),
        activity: ItemCard.Activity? = nil,
        failure: Moongate.Failure? = nil
    ) -> ItemCard {
        ItemCard(
            id: a, title: "video", coverURL: nil, status: status, activity: activity, failure: failure,
            isPinned: false, site: "youtube.com", addedAt: Date()
        )
    }

    func testTheMainButtonIsPlayOrWhatTheVideoNeeds() {
        XCTAssertEqual(DetailMainAction.decide(card: card(), primary: .play, asksSubtitleChoice: false), .play(problem: nil))

        let running = card(
            status: LibraryStatusLine(text: "正在翻译字幕", symbol: "character.bubble", tone: .active),
            activity: ItemCard.Activity(progress: 0.62, isPaused: false, detail: "")
        )
        XCTAssertEqual(DetailMainAction.decide(card: running, primary: .pause, asksSubtitleChoice: false), .progress,
                       "Progress takes the button's place; Pause is in …")

        let failed = card(
            status: LibraryStatusLine(text: "需要登录", symbol: "person.crop.circle.badge.exclamationmark", tone: .warning),
            failure: Moongate.Failure(kind: .signInRequired, message: "要先登录。", action: .login)
        )
        XCTAssertEqual(DetailMainAction.decide(card: failed, primary: .login, asksSubtitleChoice: false),
                       .problem(message: "要先登录。", fix: .login))

        let partial = card(
            status: LibraryStatusLine(text: "部分完成", symbol: "exclamationmark.triangle.fill", tone: .warning),
            failure: Moongate.Failure(kind: .subtitlesUnfinished, message: "字幕没做完。", action: .play)
        )
        XCTAssertEqual(DetailMainAction.decide(card: partial, primary: .play, asksSubtitleChoice: false),
                       .play(problem: "字幕没做完。"), "A video whose subtitles did not finish still plays first")

        XCTAssertEqual(DetailMainAction.decide(card: card(), primary: .locateFile, asksSubtitleChoice: false), .missingFile)
        XCTAssertEqual(DetailMainAction.decide(card: card(), primary: .play, asksSubtitleChoice: true), .subtitleQuestion)

        let waiting = LibraryStatusLine(text: "未开始", symbol: "clock", tone: .normal)
        XCTAssertEqual(DetailMainAction.decide(card: card(status: waiting), primary: .start, asksSubtitleChoice: false),
                       .waiting(waiting, text: "未开始", start: .start))
        XCTAssertEqual(DetailMainAction.decide(card: card(status: waiting), primary: .pause, asksSubtitleChoice: false),
                       .waiting(waiting, text: "未开始", start: nil), "Pause is never the main button")
        XCTAssertEqual(DetailMainAction.decide(card: card(), primary: .downloadAgain, asksSubtitleChoice: false),
                       .action(.downloadAgain))
        XCTAssertEqual(DetailMainAction.decide(card: card(), primary: nil, asksSubtitleChoice: false), .none)

        // A cancelled download, or one left queued when the app quit, has no
        // failure and is not complete: its way on is still the main button.
        let cancelled = LibraryStatusLine(text: "已取消", symbol: "xmark.circle", tone: .normal)
        XCTAssertEqual(DetailMainAction.decide(card: card(status: cancelled), primary: .downloadAgain, asksSubtitleChoice: false),
                       .waiting(cancelled, text: "已取消", start: .downloadAgain))
        XCTAssertEqual(DetailMainAction.decide(card: card(status: cancelled), primary: .retry, asksSubtitleChoice: false),
                       .waiting(cancelled, text: "已取消", start: .retry))
    }

    func testAPausedTaskShowsResumeAndAnExportKeepsPlay() {
        let paused = card(
            status: LibraryStatusLine(text: "已暂停", symbol: "pause.circle", tone: .normal),
            activity: ItemCard.Activity(progress: 0.4, isPaused: true, detail: "")
        )
        XCTAssertEqual(DetailMainAction.decide(card: paused, primary: .resume, asksSubtitleChoice: false), .paused,
                       "A paused task's way on is the main button, not hidden in …")
        XCTAssertEqual(DetailMainAction.paused.shownAction, .resume)
        let resume = BrowseItemActions(task: [
            BrowseItemEntry(command: .primary(.resume), targets: [a]), BrowseItemEntry(command: .cancel, targets: [a]),
        ])
        XCTAssertEqual(DetailMenu.actions(resume, main: .paused).task.map(\.command), [.cancel])

        let waiting = LibraryStatusLine(text: "已暂停", symbol: "pause.circle", tone: .normal)
        XCTAssertEqual(DetailMainAction.decide(card: card(status: waiting), primary: .resume, asksSubtitleChoice: false),
                       .waiting(waiting, text: "已暂停", start: .resume), "A paused task still in the queue resumes too")

        let exporting = card(
            status: LibraryStatusLine(text: "正在把字幕压进画面", symbol: "captions.bubble", tone: .active),
            activity: ItemCard.Activity(progress: 0.3, isPaused: false, detail: "")
        )
        XCTAssertEqual(DetailMainAction.decide(card: exporting, primary: .play, asksSubtitleChoice: false),
                       .play(problem: nil), "Making a burned-in copy does not take Play away from a finished video")
    }

    func testTheMoreMenuLeavesOutWhatThePageShowsElsewhere() {
        let entries: (BrowseItemCommand...) -> [BrowseItemEntry] = { commands in
            commands.map { BrowseItemEntry(command: $0, targets: [self.a]) }
        }
        let actions = BrowseItemActions(
            task: entries(.primary(.play), .playFromBeginning, .reprocess),
            file: entries(.showInfo, .pin, .share, .copySourceLink, .revealInFinder),
            removal: entries(.moveToTrash),
            export: entries(.exportSubtitleFile, .exportBurnedVideo)
        )
        let menu = DetailMenu.actions(actions, main: .play(problem: nil))
        // From Beginning and Pin are no longer round buttons beside Play (12-16).
        XCTAssertEqual(menu.task.map(\.command), [.playFromBeginning, .reprocess])
        XCTAssertEqual(menu.file.map(\.command), [.pin, .copySourceLink, .revealInFinder])
        let pinned = BrowseItemActions(file: entries(.showInfo, .unpin, .share))
        XCTAssertEqual(DetailMenu.actions(pinned, main: .play(problem: nil)).file.map(\.command), [.unpin])
        XCTAssertEqual(menu.removal.map(\.command), [.moveToTrash])
        XCTAssertEqual(menu.export.map(\.command), [.exportSubtitleFile, .exportBurnedVideo], "Export is in …")

        let fixing = BrowseItemActions(task: entries(.primary(.login), .retry, .cancel))
        XCTAssertEqual(DetailMenu.actions(fixing, main: .problem(message: "", fix: .login)).task.map(\.command),
                       [.retry, .cancel], "The fix is the main button, not in … again")
        let retrying = BrowseItemActions(task: entries(.retry, .cancel))
        XCTAssertEqual(DetailMenu.actions(retrying, main: .problem(message: "", fix: .retry)).task.map(\.command),
                       [.cancel], "Retry as the main button is not in … again")
        let running = BrowseItemActions(task: entries(.primary(.pause), .cancel))
        XCTAssertEqual(DetailMenu.actions(running, main: .progress).task.map(\.command), [.primary(.pause), .cancel],
                       "Pause and Cancel while a task runs")
        let asking = BrowseItemActions(task: entries(.useOwnSubtitles, .translateWithAI, .cancel))
        XCTAssertEqual(DetailMenu.actions(asking, main: .subtitleQuestion).task.map(\.command), [.cancel])
    }

    // MARK: Steps

    func testTheStepsAreTheOnesThisTaskTakes() {
        func kinds(_ configuration: LibraryProcessingConfiguration, _ state: LibraryItemState, downloads: Bool = true)
            -> [DetailStep.Kind] {
            DetailSteps.make(configuration: configuration, state: state, downloads: downloads).map(\.kind)
        }
        let recognizedAndTranslated = LibraryProcessingConfiguration(subtitleMode: "srtOnly", subtitleSource: "localASR")
        XCTAssertEqual(kinds(recognizedAndTranslated, .translating), [.download, .recognize, .translate])
        let ownSubtitle = LibraryProcessingConfiguration(subtitleMode: "srtOnly", subtitleSource: "manual")
        XCTAssertEqual(kinds(ownSubtitle, .downloading), [.download, .translate], "The video's own subtitle: no recognition")
        let platformTranslation = LibraryProcessingConfiguration(
            subtitleMode: "srtOnly", subtitleSource: "manual",
            translationSource: PlatformTargetSubtitle.librarySourceValue
        )
        XCTAssertEqual(kinds(platformTranslation, .downloading), [.download], "Its own translation: nothing to translate")
        let originalBurned = LibraryProcessingConfiguration(subtitleMode: "burnOriginal", subtitleSource: "cloudASR")
        XCTAssertEqual(kinds(originalBurned, .burning), [.download, .recognize, .burn])
        XCTAssertEqual(kinds(LibraryProcessingConfiguration(subtitleMode: "off"), .transcoding), [.download, .convert],
                       "Converting is listed while it runs")
        XCTAssertEqual(kinds(recognizedAndTranslated, .transcribing, downloads: false), [.recognize, .translate],
                       "An imported file has no download")

        let steps = DetailSteps.make(configuration: recognizedAndTranslated, state: .transcribing, downloads: true)
        XCTAssertEqual(steps.map(\.state), [.done, .current, .upcoming])
        XCTAssertEqual(DetailSteps.make(configuration: recognizedAndTranslated, state: .completed, downloads: true), [],
                       "Nothing to list once nothing runs")
    }

    // MARK: Wording

    func testTheInfoLineSaysSiteLengthAndSubtitles() {
        let localizer = Localizer(language: .zhHans)
        XCTAssertEqual(DetailWording.duration(24 * 60 + 10, localizer: localizer), "24 分钟")
        XCTAssertEqual(DetailWording.duration(72 * 60, localizer: localizer), "1 小时 12 分钟")
        XCTAssertEqual(DetailWording.duration(120 * 60, localizer: localizer), "2 小时")
        XCTAssertEqual(DetailWording.duration(20, localizer: localizer), "1 分钟")
        XCTAssertNil(DetailWording.duration(0, localizer: localizer))
        XCTAssertNil(DetailWording.duration(.nan, localizer: localizer))

        // As the iPhone's line (12-16); the date added is on the cards, not here.
        XCTAssertEqual(
            DetailWording.infoLine(site: "YouTube", duration: 49 * 60, subtitles: "简体中文字幕", localizer: localizer),
            "YouTube · 49 分钟 · 简体中文字幕"
        )
        XCTAssertEqual(DetailWording.infoLine(site: "", duration: 3600, subtitles: "有字幕", localizer: localizer),
                       "1 小时 · 有字幕", "An imported video has no site")
        XCTAssertEqual(DetailWording.infoLine(site: "", duration: nil, subtitles: nil, localizer: localizer), "",
                       "What is not known is left out")
        XCTAssertEqual(DetailWording.duration(72 * 60, localizer: Localizer(language: .en)), "1 hr 12 min")
        XCTAssertEqual(DetailWording.duration(72 * 60, localizer: Localizer(language: .zhHant)), "1 小時 12 分鐘")
    }

    func testTheSubtitlesAreNamedFromTheRecordAlone() throws {
        func item(_ roles: [LibraryArtifactRole], mode: String?, target: String?) throws -> MoongateCore.LibraryItem {
            let configuration = LibraryProcessingConfiguration(subtitleMode: mode, targetLanguage: target)
            let artifacts = try roles.map { try LibraryArtifact(role: $0, relativePath: "Talk/\($0.rawValue)") }
            let processing = ProcessingSummary(state: .completed, stage: .complete, progress: 1, configuration: configuration)
            return MoongateCore.LibraryItem(
                title: "Talk", versions: [LibraryVersion(number: 1, processing: processing, artifacts: artifacts)]
            )
        }
        let translated = try item([.video, .translatedSubtitle, .subtitleDocument], mode: "srtOnly", target: "zh-Hans")
        XCTAssertEqual(DetailWording.subtitles(translated, localizer: Localizer(language: .zhHans)), "简体中文字幕")
        XCTAssertEqual(DetailWording.subtitles(translated, localizer: Localizer(language: .en)),
                       "Simplified Chinese subtitles")
        XCTAssertEqual(DetailWording.subtitles(translated, localizer: Localizer(language: .zhHant)), "簡體中文字幕")
        let own = try item([.video, .sourceSubtitle, .subtitleDocument], mode: "burnOriginal", target: "zh-Hans")
        XCTAssertEqual(DetailWording.subtitles(own, localizer: Localizer(language: .zhHans)), "有字幕",
                       "The video's own language is not a choice worth naming")
        XCTAssertNil(DetailWording.subtitles(try item([.video], mode: "off", target: "zh-Hans"),
                                             localizer: Localizer(language: .zhHans)))
        XCTAssertNil(DetailWording.subtitles(MoongateCore.LibraryItem(title: "Talk", versions: []),
                                             localizer: Localizer(language: .zhHans)))
    }

    func testOnlyA4KPictureGetsAWord() {
        XCTAssertEqual(DetailWording.resolutionBadge(width: 3840, height: 2160), "4K")
        XCTAssertEqual(DetailWording.resolutionBadge(width: 2160, height: 3840), "4K", "A portrait 4K video too")
        XCTAssertNil(DetailWording.resolutionBadge(width: 1920, height: 1080))
        XCTAssertEqual(DetailWording.percent(ItemCard.Activity(progress: 0.62, isPaused: false, detail: "")), "62%")
        XCTAssertNil(DetailWording.percent(ItemCard.Activity(progress: 0.62, isPaused: true, detail: "")))
        XCTAssertNil(DetailWording.percent(ItemCard.Activity(progress: 0.3, isPaused: false, detail: "", isIndeterminate: true)))
    }

    func testEveryNewWordIsInAllThreeLanguages() {
        let keys = [
            L.Detail.minutes, L.Detail.hours, L.Detail.hoursMinutes, L.Detail.steps,
            L.Detail.stepDownload, L.Detail.stepConvert, L.Detail.stepRecognize, L.Detail.stepTranslate, L.Detail.stepBurn,
            L.Detail.subtitlesInLanguage, L.Detail.hasSubtitles, L.Home.resume,
        ]
        for language in ResolvedLanguage.allCases {
            for key in keys {
                XCTAssertNotNil(LocalizedStrings.table(for: language)[key], "\(key) in \(language)")
            }
        }
        XCTAssertEqual(LocalizedStrings.string(L.Detail.stepBurn, language: .zhHans), "字幕压进画面")
    }

    // MARK: Large picture

    func testTheLargePictureIsTakenFromTheMiddleAtAFewWidths() {
        XCTAssertEqual(HeroFrameLoader.pixelWidth(points: 800, scale: 2), 1920)
        XCTAssertEqual(HeroFrameLoader.pixelWidth(points: 1000, scale: 2), 2560)
        XCTAssertEqual(HeroFrameLoader.pixelWidth(points: 3000, scale: 2), 3840, "Never more than a screen needs")
        XCTAssertEqual(HeroFrameLoader.pixelWidth(points: 500, scale: 1), 1280)
        XCTAssertEqual(HeroFrameLoader.frameTime(forDuration: 600), 300)
        XCTAssertFalse(HeroFrameLoader.remembersFailure(HeroFrameLoader.FrameError.noFFmpeg),
                       "Without ffmpeg the picture is tried again once the components are installed")
        XCTAssertTrue(HeroFrameLoader.remembersFailure(CocoaError(.fileReadCorruptFile)), "A file that cannot be decoded is not")
        XCTAssertEqual(HeroFrameLoader.frameTime(forDuration: .nan), 0)

        let video = URL(fileURLWithPath: "/Videos/a video.mp4")
        let arguments = HeroFrameLoader.ffmpegArguments(video, at: 300, pixelWidth: 2560)
        XCTAssertEqual(arguments.first, "-nostdin")
        XCTAssertTrue(arguments.contains("/Videos/a video.mp4"), "The path is one argument, never through a shell")
        XCTAssertEqual(arguments.suffix(7), ["-f", "image2pipe", "-c:v", "mjpeg", "-q:v", "3", "-"])
        XCTAssertTrue(arguments.contains { $0.contains("min(2560,iw)") })

        let date = Date(timeIntervalSince1970: 1)
        XCTAssertNotEqual(
            CoverCacheKey.heroFrame(fileURL: video, modifiedAt: date, pixelWidth: 1920),
            CoverCacheKey.heroFrame(fileURL: video, modifiedAt: date, pixelWidth: 2560)
        )
        XCTAssertNotEqual(
            CoverCacheKey.heroFrame(fileURL: video, modifiedAt: date, pixelWidth: 1920),
            CoverCacheKey.videoFrame(fileURL: video, modifiedAt: date), "Not the grid's cover frame"
        )
    }

    // MARK: Wiring the views

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/Moongate/" + path), encoding: .utf8)
    }

    func testTheViewsRouteThroughTheVideosPage() throws {
        let shell = try source("Shell/BrowseShell.swift")
        // TV3b: both carry the row they came from, for the player's Up Next.
        // A home card plays when it can and otherwise opens the video's page (D1); the rule
        // itself is BrowseModel.activate's (HomeFocusTests).
        func section(_ source: String, after opening: String, before closing: String) throws -> Substring {
            let start = try XCTUnwrap(source.range(of: opening))
            let end = try XCTUnwrap(source.range(of: closing, range: start.upperBound..<source.endIndex))
            return source[start.upperBound..<end.lowerBound]
        }
        let content = try section(shell, after: "private func content(_ browse: BrowseModel) -> some View {",
                                  before: "\n    }")
        let homeCall = try section(String(content), after: "if showsHome {", before: "\n        } else {")
        let homeArguments = try section(String(homeCall), after: "HomeView(", before: "\n            )")
        let click = try section(String(homeArguments), after: "open: { id in", before: "\n                },")
        let openClear = try XCTUnwrap(click.range(of: "browse.invalidateHomeKeyboardReturn()"))
        let pendingOpen = try XCTUnwrap(click.range(of: "if let entry = adds.entry(id) {"))
        let existingOpen = try XCTUnwrap(click.range(of: "} else {", range: pendingOpen.upperBound..<click.endIndex))
        XCTAssertLessThan(openClear.lowerBound, pendingOpen.lowerBound)
        XCTAssertTrue(click[pendingOpen.upperBound..<existingOpen.lowerBound].contains("openPendingAdd(entry)"),
                      "Pointer activation of a pending add opens its existing pending UI")
        XCTAssertTrue(click[existingOpen.upperBound...].contains("browse.activate(id, upNext: layout.upNextOrder(containing: id))"),
                      "A home card goes through the one play-or-page rule (D1)")

        let clickPlay = try section(String(homeArguments), after: "play: { id in", before: "\n                },")
        let clearBeforePlay = try XCTUnwrap(clickPlay.range(of: "browse.invalidateHomeKeyboardReturn()"))
        let openPlayer = try XCTUnwrap(clickPlay.range(of: "browse.open(id, upNext: layout.upNextOrder(containing: id))"))
        XCTAssertLessThan(clearBeforePlay.lowerBound, openPlayer.lowerBound,
                          "The picture's Play clears stale return focus then opens the player with its row")
        XCTAssertTrue(shell.contains(".navigationDestination(for: BrowseRoute.self)"))
        let detail = try XCTUnwrap(shell.range(of: "private func detailPage(").map { String(shell[$0.upperBound...].prefix(900)) })
        XCTAssertTrue(detail.contains("taskTools(browse)\n            ToolbarSpacer(.fixed)\n            itemTools(on: .detail)"),
                      "Its toolbar: tasks and ＋ | Share | Show Info (D9)")
        XCTAssertTrue(detail.contains(".toolbar(removing: .search)"), "No search on a video's page")
        XCTAssertTrue(detail.contains(".inspector(isPresented: $workspace.showInspector)"))

        let player = try source("Player/PlayerPage.swift")
        // Esc leaves full screen first, then closes the player window, which
        // is not a page of the main window any more (PlayerControlsTests).
        // The picture takes the key itself; the pages without one use the command.
        XCTAssertTrue(player.contains(".onExitCommand(perform: usesNativePlayer ? nil : leaveOnEscape)"))
        XCTAssertTrue(player.contains("onClose: { [playerWindow] in playerWindow.close() }"))
        XCTAssertTrue(try source("Player/NativeVideoPlayer.swift").contains("case .close: onClose()"))
        XCTAssertTrue(player.contains("case .closeWindow: playerWindow.close()"), "Esc closes the player window")
        XCTAssertFalse(player.contains("browse.goBack()"), "The main window's page stays where it is")

        let page = try source("Detail/DetailPage.swift")
        XCTAssertTrue(page.contains(".onExitCommand { browse.goBack() }"))
        XCTAssertTrue(page.contains("DetailMenu.actions(actions, main: main)"), "… holds the video's own menu")
        XCTAssertFalse(page.contains(".glassProminent"), "The main button is white, not the accent colour")

        let home = try source("Home/HomeView.swift")
        let homeView = try section(home, after: "struct HomeView: View {", before: "\n}")
        let homeBody = try section(String(homeView), after: "var body: some View {", before: "\n    }")
        let returnKey = try section(String(homeBody), after: ".onKeyPress(.return) {", before: "\n            }")
        let requireFocus = try XCTUnwrap(returnKey.range(of: "guard let focus = map.keyboardTarget(focus, ownsKeyboard: hasKeyboard) else { return .ignored }"))
        let dispatchFocus = try XCTUnwrap(returnKey.range(of: "keyboardOpen(focus)"))
        let handled = try XCTUnwrap(returnKey.range(of: "return .handled"))
        XCTAssertLessThan(requireFocus.lowerBound, dispatchFocus.lowerBound, "Without focus Return is ignored")
        XCTAssertLessThan(dispatchFocus.lowerBound, handled.lowerBound, "A focused Return dispatches before being consumed")
        XCTAssertTrue(homeArguments.contains("keyboardOpen: { openFromHomeKeyboard($0, layout: layout, browse: browse) }"))

        let keyboardRoute = try section(shell, after: "private func openFromHomeKeyboard(", before: "\n    }")
        let ownership = try XCTUnwrap(keyboardRoute.range(of: "guard showsHome, browse.path.isEmpty, !workspace.searchPresented else { return }"))
        let clear = try XCTUnwrap(keyboardRoute.range(of: "browse.invalidateHomeKeyboardReturn()"))
        let row = try XCTUnwrap(keyboardRoute.range(of: "let row = layout.upNextOrder(containing: id)"))
        let heroCheck = try XCTUnwrap(keyboardRoute.range(of: "if target.section == .hero {"))
        XCTAssertLessThan(ownership.lowerBound, clear.lowerBound, "Only active Home can consume Return")
        XCTAssertLessThan(clear.lowerBound, heroCheck.lowerBound, "Every Home Return must clear stale focus before picking a route")
        XCTAssertLessThan(row.lowerBound, heroCheck.lowerBound, "Every route uses the originating row")
        let pendingCheck = try XCTUnwrap(keyboardRoute.range(of: "} else if let entry = adds.entry(id) {", range: heroCheck.upperBound..<keyboardRoute.endIndex))
        let shelfCheck = try XCTUnwrap(keyboardRoute.range(of: "} else {", range: pendingCheck.upperBound..<keyboardRoute.endIndex))
        XCTAssertTrue(keyboardRoute[heroCheck.upperBound..<pendingCheck.lowerBound].contains("browse.open(id, upNext: row)"),
                      "Return plays the hero directly with its Up Next row")
        XCTAssertTrue(keyboardRoute[pendingCheck.upperBound..<shelfCheck.lowerBound].contains("openPendingAdd(entry)"),
                      "Return on a pending add uses the same pending UI as a click")
        XCTAssertTrue(keyboardRoute[shelfCheck.upperBound...].contains("browse.activate(id, upNext: row, keyboardHomeTarget: target)"),
                      "Return uses the same play-or-details policy as a card click and records the focus return")
        XCTAssertTrue(home.contains("ResumeButton(card: card, localizer: localizer) { play(card.id) }"),
                      "The picture's Play plays at once")

        // One picture for both pages (12-16): a frame of the video, extended
        // under the sidebar and the toolbar with its darkening, so the part
        // under the sidebar is as dark as the part beside it.
        let banner = try source("Detail/HeroBanner.swift")
        XCTAssertTrue(home.contains("HeroBanner(card: card, subtitles: subtitles(card.id), height: height, preview: preview)"))
        // The home page's silent video goes inside the shared picture, under
        // its darkening, never over it.
        XCTAssertTrue(banner.contains("preview: preview\n            )\n            .id(card.id)\n            .overlay { HeroScrim() }"))
        XCTAssertTrue(page.contains("HeroBanner("))
        XCTAssertFalse(page.contains("HeroPicture("), "Only the shared picture draws it")
        XCTAssertFalse(home.contains("HeroPicture("))
        XCTAssertTrue(banner.contains("coverURL: card.coverURL, videoFileURL: card.videoFileURL"))
        let scrim = try XCTUnwrap(banner.range(of: ".overlay { HeroScrim() }"))
        let extension_ = try XCTUnwrap(banner.range(of: ".backgroundExtensionEffect()"))
        XCTAssertLessThan(scrim.lowerBound, extension_.lowerBound, "The darkening is extended with the picture")
        // The app is dark (12-16 D2): no page darkens itself.
        for text in [banner, page, home, player] {
            XCTAssertFalse(text.contains(".environment(\\.colorScheme, .dark)"))
        }

        let workspace = try source("LibraryWorkspaceModel.swift")
        XCTAssertTrue(workspace.contains("guard page != .detail else { return NSSound.beep() }"), "⌘F has nothing to find there")
    }

    func testThePictureFillsTheWindowWhenNothingIsUnderIt() {
        XCTAssertEqual(DetailMetrics.heroHeight(windowHeight: 848, hasContentBelow: false), 848)
        XCTAssertEqual(DetailMetrics.heroHeight(windowHeight: 200, hasContentBelow: false), 240)
        // The steps of a task under it keep their room.
        XCTAssertEqual(DetailMetrics.heroHeight(windowHeight: 800, hasContentBelow: true), 496)
        XCTAssertEqual(DetailMetrics.heroHeight(windowHeight: 2000, hasContentBelow: true), 720)
    }
}
