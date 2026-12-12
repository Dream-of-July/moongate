import AVKit
import MoongateMobileCore
import XCTest
@testable import Moongate

/// The pieces of the retired three-pane window that the browse window still
/// uses, tested by behaviour instead of by their source text.
@MainActor
final class MainWindowTests: XCTestCase {
    // MARK: Root sheets

    func testRootSheetsAreRepairsOnlyWithoutNewDownloadOrWelcome() {
        XCTAssertEqual(RootSheet.presentationOrder, [.login, .dependencySetup],
                       "The welcome sheet is retired: components are prepared on the first download")
        XCTAssertEqual(Set(RootSheet.allCases), Set(RootSheet.presentationOrder),
                       "Every root sheet has a place in the order, so none is lost")
    }

    // MARK: Player

    private func playerSession() -> (PlaybackSession, UserDefaults, String) {
        let suite = "MainWindowTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (PlaybackSession(defaults: defaults), defaults, suite)
    }

    func testThePlayerPlaysAnExplicitRequestExactlyOnce() throws {
        let (session, defaults, suite) = playerSession()
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = AVPlayerView()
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

    func testTheBackdropShowsThePictureWithoutTouchingPlayback() {
        let player = AVPlayer()
        let view = PlayerBackdrop.PictureView()
        view.pictureLayer.player = player

        XCTAssertTrue(view.layer === view.pictureLayer, "The view is the picture and nothing else")
        XCTAssertEqual(view.pictureLayer.videoGravity, .resizeAspect, "Fitted like the player's own picture")
        XCTAssertTrue(view.subviews.isEmpty, "No controls and no subtitles to mirror under the sidebar")
        XCTAssertNil(view.hitTest(.zero), "Clicks go to the player on top")
        XCTAssertEqual(player.rate, 0, "Showing the backdrop does not start the video")

        player.rate = 1
        PlayerBackdrop.dismantleNSView(view, coordinator: ())
        XCTAssertNil(view.pictureLayer.player)
        XCTAssertEqual(player.rate, 1, "Leaving does not stop it either: the player view owns playback")
        player.pause()
    }

    func testThePlayerStopsWhenItsViewGoesAway() throws {
        let (session, defaults, suite) = playerSession()
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = AVPlayerView()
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
        XCTAssertEqual(title(.components), localizer.t(L.Download.actionCheckComponents))
        XCTAssertEqual(title(.translationSettings), localizer.t(L.Download.actionTranslationSettings))
        XCTAssertEqual(title(.localRecognition(queueID: UUID())), localizer.t(L.Download.actionOpenSettings))
        XCTAssertEqual(title(.cloudRecognition(queueID: UUID())), localizer.t(L.Download.actionOpenSettings))
        XCTAssertNil(title(.retry), "Retrying is the card's own action, not a separate fix")
        XCTAssertNil(title(.none))
    }
}
