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
        XCTAssertTrue(BrowseAccessibility.coverValue(card, localizer: localizer).contains(note))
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
