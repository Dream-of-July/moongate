import MoongateMobileCore
import XCTest
@testable import Moongate
@testable import MoongateCore

/// What the on-screen text step (画面翻译) says has to reach the window: a status while
/// it runs, and a note on a video that finished without it. Before these tests the words
/// only existed in the queue item, which the window never showed for such a task.
@MainActor
final class ScreenTextPresentationTests: XCTestCase {
    private let localizer = Localizer(language: .zhHans)

    func testTheNoteOfAFinishedTaskReachesItsCard() {
        let note = CoreL10n.t(L.ScreenText.noteNotFinished, CoreL10n.t(L.ScreenText.cannotReadFrames))
        var item = makeItem()
        item.stage = .done
        item.screenTextNote = note
        item.statusText = note

        let card = card(for: item)

        XCTAssertNil(card.failure, "The video and its subtitles are fine")
        XCTAssertNil(card.activity)
        XCTAssertEqual(card.note, note)
        // U5: a finished video's note is in the inspector, not on its cover, and
        // VoiceOver reads the cover as it is shown.
        XCTAssertFalse(BrowseAccessibility.coverValue(card, localizer: localizer).contains(note))
        XCTAssertEqual(InspectorStatusRow.make(card: card, action: nil, asksForSubtitleChoice: false), .note(note))
    }

    func testEveryNoteTheStepLeavesIsShown() {
        for note in [
            CoreL10n.t(L.ScreenText.noteResumeSkipped),
            CoreL10n.t(L.ScreenText.noteImagesUnsupported),
            CoreL10n.t(L.ScreenText.noteNotFinished, CoreL10n.t(L.ScreenText.reasonServiceUnsupported)),
        ] {
            var item = makeItem()
            item.stage = .done
            item.screenTextNote = note
            XCTAssertEqual(card(for: item).note, note)
        }
    }

    func testAFinishedTaskWithoutANoteLooksAsBefore() {
        var item = makeItem()
        item.stage = .done
        XCTAssertNil(card(for: item).note)
        XCTAssertNil(LibraryWorkspaceModel.liveDetails(for: item).screenTextNote)
    }

    func testANoteNeverCarriesAnAddressQueryOrAFullPath() {
        var item = makeItem()
        item.stage = .done
        item.screenTextNote = CoreL10n.t(
            L.ScreenText.noteNotFinished, "https://llm.example.com/v1/chat?api_key=sk-secret /Users/someone/private/clip.mp4"
        )
        let note = card(for: item).note ?? ""
        XCTAssertFalse(note.isEmpty)
        XCTAssertFalse(note.contains("sk-secret"), note)
        XCTAssertFalse(note.contains("/Users/someone"), note)
    }

    func testAPartlyFinishedTaskSaysItOnceInItsFailure() {
        let note = CoreL10n.t(L.ScreenText.noteImagesUnsupported)
        var item = makeItem()
        item.stage = .done
        item.partialFailure = true
        item.screenTextNote = note
        item.statusText = "烧录失败 · " + note

        let card = card(for: item)

        XCTAssertNil(card.note, "The failure line already carries it")
        XCTAssertNotNil(card.failure)
        XCTAssertEqual(LibraryWorkspaceModel.liveDetails(for: item).failureReason, "烧录失败 · " + note)
    }

    func testWhileThePictureIsReadTheCardSaysWhatIsHappening() {
        for status in [
            CoreL10n.t(L.ScreenText.statusPreparing),
            CoreL10n.t(L.ScreenText.statusRecognising),
            CoreL10n.t(L.ScreenText.statusWaiting),
            CoreL10n.t(L.ScreenText.statusSelecting),
        ] {
            var item = makeItem()
            item.stage = .translating
            item.progressPhase = .screenText
            item.statusText = status

            let details = LibraryWorkspaceModel.liveDetails(for: item)
            XCTAssertEqual(details.phaseStatus, status)
            XCTAssertTrue(LibraryDisplay.liveDetail(details, localizer: localizer).contains(status))
            XCTAssertTrue(card(for: item).activity?.detail.contains(status) == true)
            XCTAssertNil(card(for: item).note)
        }
    }

    func testOtherPhasesKeepTheirOwnLine() {
        var item = makeItem()
        item.stage = .translating
        item.progressPhase = .translate
        item.statusText = "internal translation status"

        let details = LibraryWorkspaceModel.liveDetails(for: item)
        XCTAssertNil(details.phaseStatus)
        XCTAssertFalse(LibraryDisplay.liveDetail(details, localizer: localizer).contains("internal"))
    }

    // MARK: Indeterminate progress while the recogniser is prepared

    /// The first reading by a new build waits a minute or more while the system prepares
    /// its recognition model. The phase has no fraction then, so the bars animate instead
    /// of standing at the last value; everything else keeps showing a fraction.
    func testOnlyTheScreenTextStepWithoutAFractionIsIndeterminate() {
        typealias Case = (QueueManager.ItemStage, QueueProgressPhase?, Double?, Bool, Bool, String)
        let cases: [Case] = [
            (.translating, .screenText, nil, false, true, "preparing or waiting: no fraction yet"),
            (.translating, .screenText, 0, false, false, "reading reported its first fraction"),
            (.translating, .screenText, 0.42, false, false, "reading"),
            (.translating, .screenText, nil, true, false, "paused keeps the frozen bar"),
            (.translating, .translate, nil, false, false, "subtitle translation is unchanged"),
            (.translating, .glosses, nil, false, false, "term notes are unchanged"),
            (.translating, nil, nil, false, false, "no phase yet"),
            (.downloading, .screenText, nil, false, false, "only while the step runs"),
            (.done, .screenText, nil, false, false, "finished"),
            (.failed("x"), .screenText, nil, false, false, "failed"),
        ]
        for (stage, phase, fraction, paused, expected, label) in cases {
            XCTAssertEqual(
                LibraryWorkspaceModel.progressIsIndeterminate(
                    stage: stage, phase: phase, phaseProgress: fraction, isPaused: paused
                ),
                expected,
                label
            )
        }
    }

    func testWhileTheRecogniserIsPreparedTheBarAnimatesAndTotalsKeepTheirValue() {
        var item = makeItem()
        item.stage = .translating
        item.progressPhase = .screenText
        item.progress = nil
        item.overallProgress = 0.6
        item.statusText = CoreL10n.t(L.ScreenText.statusPreparing)

        XCTAssertTrue(LibraryWorkspaceModel.liveDetails(for: item).isProgressIndeterminate)
        let activity = card(for: item).activity
        XCTAssertEqual(activity?.isIndeterminate, true)
        XCTAssertNil(activity?.shownProgress, "The bar animates")
        XCTAssertEqual(activity?.progress ?? 0, 0.6, accuracy: 0.0001, "The toolbar total does not drop back")
        XCTAssertFalse(
            BrowseAccessibility.coverValue(card(for: item), localizer: localizer).contains("60%"),
            "VoiceOver does not read out a stale amount"
        )
        // The Dock reads the task's own progress, which keeps its last value.
        XCTAssertEqual(item.dockProgressTask.overallProgress, 0.6)
    }

    func testOnceReadingReportsProgressTheBarShowsTheFractionAgain() {
        var item = makeItem()
        item.stage = .translating
        item.progressPhase = .screenText
        item.progress = 0.3
        item.overallProgress = 0.65
        item.statusText = CoreL10n.t(L.ScreenText.statusRecognising)

        XCTAssertFalse(LibraryWorkspaceModel.liveDetails(for: item).isProgressIndeterminate)
        let activity = card(for: item).activity
        XCTAssertEqual(activity?.isIndeterminate, false)
        XCTAssertEqual(activity?.shownProgress ?? 0, 0.65, accuracy: 0.0001)
    }

    func testAPausedTaskKeepsItsFrozenBarWhilePreparing() {
        var item = makeItem()
        item.stage = .translating
        item.progressPhase = .screenText
        item.progress = nil
        item.overallProgress = 0.6
        item.isPaused = true

        XCTAssertFalse(LibraryWorkspaceModel.liveDetails(for: item).isProgressIndeterminate)
        XCTAssertEqual(card(for: item).activity?.shownProgress ?? 0, 0.6, accuracy: 0.0001)
    }

    // MARK: Fixtures

    private func card(for item: QueueManager.QueueItem) -> ItemCard {
        let now = Date(timeIntervalSince1970: 100)
        let processing = LibraryWorkspaceModel.recordedProcessing(for: item, at: now)
        let libraryItem = LibraryItem(
            title: item.title,
            versions: [LibraryVersion(number: 1, processing: processing)],
            createdAt: now,
            updatedAt: now
        )
        return BrowseModel.card(
            for: libraryItem,
            processing: processing,
            details: LibraryWorkspaceModel.liveDetails(for: item),
            localizer: localizer
        )
    }

    private func makeItem() -> QueueManager.QueueItem {
        var settings = AppSettings()
        settings.screenTextEnabled = true
        return QueueManager.QueueItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: "Fixture",
            thumbnailURL: nil,
            info: VideoInfo(
                sourceURL: "https://example.com/v", videoID: "v", title: "Fixture",
                durationText: nil, thumbnailURL: nil, uploader: nil, formats: [], subtitles: []
            ),
            request: DownloadRequest(
                url: "https://example.com/v", videoID: "v", formatID: "best",
                subtitleLangs: [], autoSubtitleLangs: [],
                destinationDirectory: FileManager.default.temporaryDirectory
            ),
            chineseMode: .srtOnly,
            settings: settings,
            stage: .queued,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: false),
            workPlan: TaskWorkPlan(
                shouldTranscode: false, shouldTranslate: true, shouldTranslateScreenText: true, shouldBurn: false
            ),
            resultFiles: [],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
    }
}
