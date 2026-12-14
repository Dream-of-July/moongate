import Foundation
import MoongateMobileCore
import XCTest
@testable import Moongate
@testable import MoongateCore

/// Three download failures checked for real (closed proxy port, an outdated yt-dlp,
/// a 40 MB disk image): while the task was in the queue each card said why and offered
/// the right button, but after a restart only "任务未完成，请重试。" with "重新下载" was
/// left, although the library record kept the classified cause. The card now reads that
/// cause when there is no live task. And on any disk but the startup disk the space
/// check read 0 bytes free ("只剩 Zero KB") and refused every download whose size was known.
@MainActor
final class SavedFailureAfterRestartTests: XCTestCase {
    private let localizer = Localizer(language: .zhHans)

    // MARK: After a restart

    func testANetworkFailureStillSaysSoAfterARestart() throws {
        let card = try cardAfterRestart(for: MoongateCore.Failure(kind: .network, stage: .download))
        XCTAssertEqual(card.failure?.kind, .network)
        XCTAssertEqual(card.failure?.message, localizer.t(L.Download.failureNetwork))
        XCTAssertEqual(card.failure?.action, .downloadAgain)
    }

    func testOutdatedComponentsStillOfferTheUpdateAfterARestart() throws {
        let card = try cardAfterRestart(for: MoongateCore.Failure(kind: .componentOutdated, stage: .download, component: .ytDlp))
        XCTAssertEqual(card.failure?.kind, .componentOutdated)
        XCTAssertEqual(card.failure?.message, localizer.t(L.Download.failureComponentOutdated))
        XCTAssertEqual(card.failure?.action, .updateComponents)
        // The button then reads 「更新下载组件」, not 「检查下载组件…」.
        let action = try XCTUnwrap(card.failure?.action)
        XCTAssertEqual(
            LibraryDisplay.actionTitle(action, componentsOutdated: card.failure?.kind == .componentOutdated, localizer: localizer),
            localizer.t(L.Download.actionUpdateComponents)
        )
    }

    func testAFullDiskStillSaysSoAfterARestart() throws {
        let card = try cardAfterRestart(for: MoongateCore.Failure(kind: .diskFull, stage: .download))
        XCTAssertEqual(card.failure?.kind, .other)
        XCTAssertEqual(card.failure?.message, localizer.t(L.Library.diskFullDetail))
        XCTAssertEqual(card.failure?.action, .downloadAgain)
    }

    func testOtherSavedFailuresReadAsBefore() throws {
        let card = try cardAfterRestart(for: MoongateCore.Failure(kind: .other, stage: .download))
        XCTAssertEqual(card.failure?.kind, .other)
        XCTAssertEqual(card.failure?.message, localizer.t(L.Library.processingFailedDetail))
        XCTAssertEqual(card.failure?.action, .downloadAgain)

        // A record written before failures were kept has no cause: unchanged.
        let old = ProcessingAttention(kind: .processingFailed, primaryAction: .retry, stage: .recovery)
        XCTAssertNil(LibraryDisplay.savedFailureDetail(old, localizer: localizer))
        XCTAssertEqual(LibraryWorkspaceModel.savedRetryAction(canRedoMissingSteps: false, failure: nil), .downloadAgain)
    }

    func testTheSavedActionFollowsTheSavedCause() {
        XCTAssertEqual(
            LibraryWorkspaceModel.savedRetryAction(canRedoMissingSteps: false, failure: MoongateCore.Failure(kind: .componentOutdated)),
            .updateComponents
        )
        for kind in [FailureKind.network, .diskFull, .other] {
            XCTAssertEqual(
                LibraryWorkspaceModel.savedRetryAction(canRedoMissingSteps: false, failure: MoongateCore.Failure(kind: kind)),
                .downloadAgain, kind.rawValue
            )
            XCTAssertEqual(
                LibraryWorkspaceModel.savedRetryAction(canRedoMissingSteps: true, failure: MoongateCore.Failure(kind: kind)),
                .retry, kind.rawValue
            )
        }
    }

    // MARK: Free space

    func testADiskThatDoesNotAnswerImportantUsageReportsItsPlainFreeSpace() {
        // What a 40 MB HFS+, APFS or exFAT disk image answered: 0 for important usage.
        XCTAssertEqual(BurnSpaceCheck.capacity(importantUsage: 0, plain: 40_919_040), 40_919_040)
        // The startup disk: important usage counts purgeable space and wins.
        XCTAssertEqual(BurnSpaceCheck.capacity(importantUsage: 160_000_000_000, plain: 104_000_000_000), 160_000_000_000)
        XCTAssertEqual(BurnSpaceCheck.capacity(importantUsage: nil, plain: 1_000), 1_000)
        XCTAssertEqual(BurnSpaceCheck.capacity(importantUsage: 0, plain: nil), 0)
        XCTAssertNil(BurnSpaceCheck.capacity(importantUsage: nil, plain: nil))
    }

    func testTheDownloadCheckUsesTheFreeSpaceTheDiskReports() {
        let shortfall = DownloadSpaceCheck.shortfall(
            estimatedBytes: 1_499_620_487,
            formatID: "bv*[height=2160]+ba/b[height=2160]/bv*[height<=2160]+ba/b[height<=2160]",
            destinationDirectory: URL(fileURLWithPath: "/Volumes/Small"),
            available: { _ in BurnSpaceCheck.capacity(importantUsage: 0, plain: 40_919_040) }
        )
        XCTAssertEqual(shortfall?.available, 40_919_040, "the free space, not 0")
        XCTAssertNil(
            DownloadSpaceCheck.shortfall(
                estimatedBytes: 10_000_000, formatID: "18",
                destinationDirectory: URL(fileURLWithPath: "/Volumes/Small"),
                available: { _ in BurnSpaceCheck.capacity(importantUsage: 0, plain: 40_919_040) }
            ),
            "a small download fits on a disk that only reports plain free space"
        )
    }

    func testTheStartupDiskStillReportsFreeSpace() throws {
        let free = try XCTUnwrap(BurnSpaceCheck.availableCapacity(FileManager.default.temporaryDirectory))
        XCTAssertGreaterThan(free, 0)
    }

    // MARK: Disk-full sentence

    func testTheDiskFullSentenceNamesNoFixedFolder() {
        let original = CoreL10n.language
        defer { CoreL10n.setLanguage(original) }
        for language in [AppLanguage.zhHans, .zhHant, .en] {
            CoreL10n.setAppLanguage(language)
            let text = YtDlpEngine._testFriendlyDownloadReason(
                stderrTail: "ERROR: unable to write data: [Errno 28] No space left on device"
            )
            XCTAssertFalse(text.contains("Moongate"), "the save location can be any folder: \(text)")
        }
    }

    // MARK: Helpers

    /// A task that failed with `failure`, recorded the way the queue sync records it,
    /// written to JSON and read back (a restart), shown without a live task.
    private func cardAfterRestart(for failure: MoongateCore.Failure) throws -> ItemCard {
        var item = makeItem()
        item.stage = .failed("reason the restart forgets")
        item.failure = failure
        var library = LibraryEnvelope()
        LibraryWorkspaceModel.record([item], into: &library)
        let saved = try XCTUnwrap(library.items.first)
        let reread = try JSONDecoder().decode(LibraryItem.self, from: JSONEncoder().encode(saved))
        let processing = try XCTUnwrap(reread.latestVersion?.processing)
        XCTAssertEqual(processing.state, .failed)
        XCTAssertEqual(processing.attention?.currentFailure?.kind, failure.kind, "the cause is on disk")
        // Without a live task and without a video, the workspace asks the record.
        let action = LibraryWorkspaceModel.savedRetryAction(
            canRedoMissingSteps: false, failure: processing.attention?.currentFailure
        )
        return BrowseModel.card(for: reread, processing: processing, details: nil, action: action, localizer: localizer)
    }

    private func makeItem() -> QueueManager.QueueItem {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("saved-failure", isDirectory: true)
        return QueueManager.QueueItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: "Me at the zoo",
            thumbnailURL: nil,
            info: VideoInfo(
                sourceURL: "https://www.youtube.com/watch?v=jNQXAC9IVRw", videoID: "jNQXAC9IVRw",
                title: "Me at the zoo", durationText: nil, thumbnailURL: nil, uploader: nil,
                formats: [], subtitles: []
            ),
            request: DownloadRequest(
                url: "https://www.youtube.com/watch?v=jNQXAC9IVRw", videoID: "jNQXAC9IVRw", formatID: "best",
                subtitleLangs: [], autoSubtitleLangs: [],
                destinationDirectory: directory
            ),
            chineseMode: .off,
            settings: AppSettings(),
            stage: .queued,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false),
            workPlan: TaskWorkPlan(queuePlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false)),
            resultFiles: [],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
    }
}
