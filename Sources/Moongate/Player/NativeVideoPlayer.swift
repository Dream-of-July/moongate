import AVKit
import SwiftUI

/// AVKit's player with the system controls, showing the session's player and
/// its soft subtitle. It stops when the view goes away, and an explicit Play
/// request starts playback exactly once, where the video was left or from the
/// beginning. The session pauses it when the main window is hidden.
struct NativeVideoPlayer: NSViewRepresentable {
    let session: PlaybackSession
    /// The session's player, passed in so a new one updates the view.
    let player: AVPlayer
    let appearance: SubtitleOverlayAppearance
    let playbackRequestID: UUID?
    /// The request asks for the beginning, not for where the video was left.
    var playsFromBeginning = false
    let onPlaybackRequestHandled: (UUID) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let playerView = AVPlayerView()
        Self.configure(playerView)
        playerView.player = player

        let session = session
        let host = SubtitleOverlayHost(
            playerView: playerView, session: session, appearance: appearance,
            videoSize: { [weak session] in session?.videoSize }
        )
        // The picture the app draws itself (TV4), under the subtitles.
        let picture = SoftwareVideoView(frame: playerView.contentOverlayView?.bounds ?? .zero)
        if let overlay = playerView.contentOverlayView {
            host.frame = overlay.bounds
            overlay.addSubview(picture)
            overlay.addSubview(host)
        }
        session.onVideoSizeChange = { [weak host] in host?.needsLayout = true }
        session.onSoftwareRendererChange = { [weak session, weak picture] in
            guard let session else { return }
            picture?.show(session.softwareRenderer, covers: session.decodesInSoftware)
        }
        context.coordinator.picture = picture
        context.coordinator.allowsPictureInPicture = playerView.allowsPictureInPicturePlayback
        Self.configureSoftwarePicture(playerView, coordinator: context.coordinator, session: session)
        session.attachView()
        context.coordinator.session = session
        context.coordinator.overlay = host
        context.coordinator.watchSpace(in: playerView)
        context.coordinator.handle(
            playbackRequestID, fromBeginning: playsFromBeginning, in: playerView, onHandled: onPlaybackRequestHandled
        )
        return playerView
    }

    func updateNSView(_ playerView: AVPlayerView, context: Context) {
        if playerView.player !== player {
            playerView.player = player
            session.attachView()
        }
        Self.configureSoftwarePicture(playerView, coordinator: context.coordinator, session: session)
        if let overlay = context.coordinator.overlay, overlay.rootView.appearance != appearance {
            overlay.rootView = SubtitleOverlayView(session: session, appearance: appearance, chrome: overlay.chrome)
        }
        context.coordinator.handle(
            playbackRequestID, fromBeginning: playsFromBeginning, in: playerView, onHandled: onPlaybackRequestHandled
        )
    }

    /// The system's floating bar, with its speed menu. Now Playing is the
    /// page's own (`NowPlayingController`), with the library's title and cover.
    static func configure(_ playerView: AVPlayerView) {
        playerView.controlsStyle = .floating
        playerView.videoGravity = .resizeAspect
        playerView.updatesNowPlayingInfoCenter = false
    }

    /// A picture the app draws has no Picture in Picture: the system's own
    /// path would show nothing (TV4). AirPlay video is off in the session.
    static func configureSoftwarePicture(_ playerView: AVPlayerView, coordinator: Coordinator, session: PlaybackSession) {
        let allows = !session.decodesInSoftware && coordinator.allowsPictureInPicture
        if playerView.allowsPictureInPicturePlayback != allows { playerView.allowsPictureInPicturePlayback = allows }
        coordinator.picture?.show(session.softwareRenderer, covers: session.decodesInSoftware)
    }

    static func dismantleNSView(_ playerView: AVPlayerView, coordinator: Coordinator) {
        coordinator.stopWatchingSpace()
        coordinator.session?.detachView()
        coordinator.session?.onVideoSizeChange = nil
        coordinator.session?.onSoftwareRendererChange = nil
        coordinator.picture?.show(nil, covers: false)
        playerView.player = nil
        coordinator.session = nil
        coordinator.overlay = nil
        coordinator.picture = nil
    }

    @MainActor
    final class Coordinator {
        weak var session: PlaybackSession?
        weak var overlay: SubtitleOverlayHost?
        weak var picture: SoftwareVideoView?
        /// The view's own setting, given back for a file the system draws.
        var allowsPictureInPicture = false
        private var handledPlaybackRequestID: UUID?
        private var spaceMonitor: Any?

        /// Space plays and pauses wherever the keyboard is in this window, the
        /// transcript's list too, and gives way to text and buttons
        /// (`PlayerKeys`). Sheets and popovers are windows of their own.
        func watchSpace(in playerView: AVPlayerView) {
            stopWatchingSpace()
            spaceMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak playerView] event in
                let keyCode = event.keyCode, modifiers = event.modifierFlags, isRepeat = event.isARepeat
                let eventWindow = event.window.map(ObjectIdentifier.init)
                // Local monitors run on the main thread.
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard let self, let playerView, let window = playerView.window,
                          eventWindow == ObjectIdentifier(window), !playerView.isHiddenOrHasHiddenAncestor,
                          let session = self.session, session.canControlPlayback,
                          PlayerKeys.spacePlaysOrPauses(
                              keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat,
                              responder: PlayerKeys.responder(window.firstResponder)
                          )
                    else { return false }
                    session.togglePlayback()
                    return true
                }
                return handled ? nil : event
            }
        }

        func stopWatchingSpace() {
            if let spaceMonitor { NSEvent.removeMonitor(spaceMonitor) }
            spaceMonitor = nil
        }

        func handle(
            _ playbackRequestID: UUID?, fromBeginning: Bool = false, in playerView: AVPlayerView,
            onHandled: (UUID) -> Void
        ) {
            guard let playbackRequestID, handledPlaybackRequestID != playbackRequestID,
                  let player = playerView.player else { return }
            handledPlaybackRequestID = playbackRequestID
            if let session, session.player === player {
                // The session plays once the start position is set.
                session.startPlayback(fromBeginning: fromBeginning)
            } else {
                if fromBeginning { player.seek(to: .zero) }
                player.play()
            }
            onHandled(playbackRequestID)
        }
    }
}
