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

    func testThePlayerPlaysAnExplicitRequestExactlyOnce() throws {
        let view = AVPlayerView()
        let coordinator = NativeVideoPlayer.Coordinator()
        let url = URL(fileURLWithPath: "/nonexistent.mp4")
        let request = UUID()
        var handled: [UUID] = []

        coordinator.load(url, into: view, playbackRequestID: nil, onPlaybackRequestHandled: { handled.append($0) })
        let player = try XCTUnwrap(view.player)
        XCTAssertEqual(player.rate, 0, "Showing a video does not start it")

        coordinator.load(url, into: view, playbackRequestID: request, onPlaybackRequestHandled: { handled.append($0) })
        XCTAssertEqual(player.rate, 1)
        player.pause()

        // SwiftUI updates the view again with the same request.
        coordinator.load(url, into: view, playbackRequestID: request, onPlaybackRequestHandled: { handled.append($0) })
        XCTAssertEqual(player.rate, 0, "An old request does not start playback again")
        XCTAssertEqual(handled, [request])
        XCTAssertTrue(view.player === player, "The same file keeps its player")
    }

    func testThePlayerStopsWhenItsViewGoesAway() throws {
        let view = AVPlayerView()
        let coordinator = NativeVideoPlayer.Coordinator()
        coordinator.load(
            URL(fileURLWithPath: "/nonexistent.mp4"), into: view,
            playbackRequestID: UUID(), onPlaybackRequestHandled: { _ in }
        )
        let player = try XCTUnwrap(view.player)
        XCTAssertEqual(player.rate, 1)

        NativeVideoPlayer.dismantleNSView(view, coordinator: coordinator)
        XCTAssertEqual(player.rate, 0)
        XCTAssertNil(view.player)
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
