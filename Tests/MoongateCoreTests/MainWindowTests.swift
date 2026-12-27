import AVFoundation
import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// The pieces of the retired three-pane window that the browse window still
/// uses, tested by behaviour instead of by their source text.
@MainActor
final class MainWindowTests: XCTestCase {
    // MARK: Root sheets

    func testRootSheetsAreRepairsOnlyWithoutNewDownloadOrWelcome() {
        XCTAssertEqual(RootSheet.presentationOrder, [.login, .dependencySetup, .localRecognition],
                       "The welcome sheet is retired: components are prepared on the first download; a waiting task's recognition setup opens where the task is")
        XCTAssertEqual(Set(RootSheet.allCases), Set(RootSheet.presentationOrder),
                       "Every root sheet has a place in the order, so none is lost")
    }

    // MARK: Player

    private func playerSession() -> (PlaybackSession, UserDefaults, String) {
        let suite = "MainWindowTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (PlaybackSession(defaults: defaults), defaults, suite)
    }

    func testChapterAndRestartAreSeparatePlaybackRequests() {
        let item = UUID()
        let chapter = LibraryWorkspaceModel.PlaybackRequest(itemID: item, startSeconds: 3495)
        XCTAssertEqual(chapter.itemID, item)
        XCTAssertEqual(chapter.startSeconds, 3495)
        XCTAssertFalse(chapter.fromBeginning)
        let restart = LibraryWorkspaceModel.PlaybackRequest(itemID: item, fromBeginning: true)
        XCTAssertTrue(restart.fromBeginning)
        XCTAssertNil(restart.startSeconds)
        XCTAssertNotEqual(restart.requestID, chapter.requestID)
    }

    func testThePlayerPlaysAnExplicitRequestExactlyOnce() throws {
        let (session, defaults, suite) = playerSession()
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = PlayerSurfaceView(frame: .zero)
        let coordinator = NativeVideoPlayer.Coordinator()
        let url = URL(fileURLWithPath: "/nonexistent.mp4")
        let request = UUID()
        var handled: [UUID] = []

        session.setVideo(url, hasBurnedSubtitles: false)
        let player = try XCTUnwrap(session.player)
        view.player = player
        coordinator.handle(nil, in: view, onHandled: { handled.append($0) })
        XCTAssertEqual(player.rate, 0, "Showing a video does not start it")

        coordinator.handle(request, in: view, onHandled: { handled.append($0) })
        XCTAssertEqual(player.rate, 1)
        player.pause()

        // SwiftUI updates the view again with the same request.
        coordinator.handle(request, in: view, onHandled: { handled.append($0) })
        XCTAssertEqual(player.rate, 0, "An old request does not start playback again")
        XCTAssertEqual(handled, [request])
        session.setVideo(url, hasBurnedSubtitles: false)
        XCTAssertTrue(session.player === player, "The same file keeps its player")
        session.setVideo(URL(fileURLWithPath: "/other.mp4"), hasBurnedSubtitles: false)
        XCTAssertFalse(session.player === player, "Another file gets a new player")
        XCTAssertTrue(session.isObservingTime, "The new player is followed too")
    }

    func testThePlayerStopsWhenItsViewGoesAway() throws {
        let (session, defaults, suite) = playerSession()
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = PlayerSurfaceView(frame: .zero)
        let coordinator = NativeVideoPlayer.Coordinator()
        session.setVideo(URL(fileURLWithPath: "/nonexistent.mp4"), hasBurnedSubtitles: false)
        let player = try XCTUnwrap(session.player)
        view.player = player
        coordinator.session = session
        coordinator.handle(UUID(), in: view, onHandled: { _ in })
        XCTAssertEqual(player.rate, 1)
        XCTAssertTrue(session.isObservingTime)

        NativeVideoPlayer.dismantleNSView(view, coordinator: coordinator)
        XCTAssertEqual(player.rate, 0)
        XCTAssertNil(view.player)
        XCTAssertFalse(session.isObservingTime, "The time observer leaves with the view")

        session.attachView()
        XCTAssertTrue(session.isObservingTime, "A new view follows playback again")
        session.close()
        XCTAssertFalse(session.isObservingTime)
    }

    // MARK: Fixes for links that could not be added

    func testEachFailureOffersTheFixThatMatchesIt() {
        let localizer = Localizer(language: .en)
        func title(_ recovery: NewDownloadIssue.Recovery) -> String? {
            PendingAddFix.title(for: recovery, localizer: localizer)
        }

        XCTAssertEqual(title(.login(site: "example.com", url: nil)), localizer.t(L.Download.actionLogin))
        // The fix says what it does: the app prepares the components again itself, or
        // the component sheet installs them.
        XCTAssertEqual(title(.components), localizer.t(L.Download.actionInstallComponents))
        XCTAssertEqual(
            PendingAddFix.title(for: .components, repairsAutomatically: true, localizer: localizer),
            localizer.t(L.Download.actionRepairComponents)
        )
        XCTAssertEqual(
            PendingAddFix.title(for: .components, componentsOutdated: true, repairsAutomatically: true, localizer: localizer),
            localizer.t(L.Download.actionUpdateComponents)
        )
        XCTAssertEqual(title(.translationSettings), localizer.t(L.Download.actionTranslationSettings))
        XCTAssertEqual(title(.localRecognition(queueID: UUID())), localizer.t(L.Download.actionOpenSettings))
        XCTAssertEqual(title(.cloudRecognition(queueID: UUID())), localizer.t(L.Download.actionOpenSettings))
        XCTAssertNil(title(.retry), "Retrying is the card's own action, not a separate fix")
        XCTAssertNil(title(.none))
    }

    // MARK: Player page without a picture

    /// Why the picture is not there, in this order: a conversion that will make it
    /// playable, a picture this Mac cannot decode, a format the player does not open,
    /// a file that would not open after all, a file that is gone, and last the task
    /// the video still waits for.
    func testThePlayerPageSaysWhyThereIsNoPicture() {
        typealias Reason = PlayerUnavailableReason
        let video = URL(fileURLWithPath: "/nonexistent-player-page.mkv")
        func files(_ playback: EmbeddedPlayback, exists: Bool = true) -> LibraryWorkspaceModel.FileStatus {
            LibraryWorkspaceModel.FileStatus(videoURL: video, videoExists: exists, embeddedPlayback: playback)
        }
        func details(paused: Bool = false, conversion: Double? = nil) -> LibraryWorkspaceModel.LiveQueueDetails {
            LibraryWorkspaceModel.LiveQueueDetails(
                queueID: UUID(), speedText: nil, remainingSeconds: nil, remainingIsApproximate: false,
                isEstimatingRemaining: false, isPaused: paused, isWaitingForSlot: false,
                failureReason: nil, failureKind: nil, queuedReadiness: nil,
                backgroundConversionFraction: conversion
            )
        }
        let transcoding = ProcessingSummary(state: .transcoding, stage: .transcode, progress: 0.5)
        let translating = ProcessingSummary(state: .translating, stage: .translate, progress: 0.5)
        let completed = ProcessingSummary(state: .completed, stage: .complete, progress: 1)
        let downloading = ProcessingSummary(state: .downloading, stage: .download, progress: 0.2)
        let undecodable = files(.undecodable(codec: "av01"))

        XCTAssertEqual(
            Reason.decide(files: undecodable, processing: transcoding, details: details(), failedToOpen: false),
            .converting
        )
        XCTAssertEqual(
            Reason.decide(files: undecodable, processing: translating, details: details(conversion: 0.3), failedToOpen: false),
            .converting, "Converting behind another step"
        )
        XCTAssertEqual(
            Reason.decide(files: undecodable, processing: transcoding, details: details(paused: true), failedToOpen: false),
            .processing, "Paused: the task says so, with Resume, not that this Mac cannot play it"
        )
        XCTAssertEqual(
            Reason.decide(files: undecodable, processing: completed, details: nil, failedToOpen: false),
            .undecodable(conversionFailed: false)
        )
        XCTAssertEqual(
            Reason.decide(
                files: undecodable, processing: completed, details: nil, failedToOpen: false, conversionKeptOriginal: true
            ),
            .undecodable(conversionFailed: true)
        )
        XCTAssertEqual(
            Reason.decide(files: files(.unavailable), processing: completed, details: nil, failedToOpen: false),
            .unsupportedFormat
        )
        XCTAssertEqual(
            Reason.decide(files: files(.supported), processing: completed, details: nil, failedToOpen: true),
            .cannotOpen
        )
        XCTAssertEqual(
            Reason.decide(files: files(.supported, exists: false), processing: completed, details: nil, failedToOpen: false),
            .fileMissing
        )
        XCTAssertEqual(
            Reason.decide(files: LibraryWorkspaceModel.FileStatus(), processing: downloading, details: details(), failedToOpen: false),
            .processing
        )

        let localizer = Localizer(language: .zhHans)
        XCTAssertEqual(localizer.t(L.Library.playerConverting), "正在转换格式，完成后就能在这里播放")
        XCTAssertEqual(localizer.t(L.Library.pictureUndecodable), "这台 Mac 播放不了这个视频的画面")
        XCTAssertEqual(localizer.t(L.Library.playerConversionFailed), "格式没转换成功")
        XCTAssertEqual(localizer.t(L.Library.playerUnsupportedFormat), "这个格式不能在这里播放")
        XCTAssertEqual(localizer.t(L.Library.playerCannotOpen), "这个视频打不开")
        XCTAssertEqual(localizer.t(L.Library.playerFileMissing), "找不到这个视频文件")
    }
}
