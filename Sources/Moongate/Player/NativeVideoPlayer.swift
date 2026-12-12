import AVKit
import SwiftUI

/// AVKit's player with the system controls, showing the session's player and
/// its soft subtitle. It stops when the view goes away, and an explicit Play
/// request starts playback exactly once. The session pauses it when the main
/// window is hidden.
struct NativeVideoPlayer: NSViewRepresentable {
    let session: PlaybackSession
    /// The session's player, passed in so a new one updates the view.
    let player: AVPlayer
    let appearance: SubtitleOverlayAppearance
    let playbackRequestID: UUID?
    let onPlaybackRequestHandled: (UUID) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let playerView = AVPlayerView()
        playerView.controlsStyle = .floating
        playerView.videoGravity = .resizeAspect
        playerView.player = player

        let session = session
        let host = SubtitleOverlayHost(
            playerView: playerView,
            root: SubtitleOverlayView(session: session, appearance: appearance),
            videoSize: { [weak session] in session?.videoSize }
        )
        if let overlay = playerView.contentOverlayView {
            host.frame = overlay.bounds
            overlay.addSubview(host)
        }
        session.onVideoSizeChange = { [weak host] in host?.needsLayout = true }
        session.attachView()
        context.coordinator.session = session
        context.coordinator.overlay = host
        context.coordinator.handle(playbackRequestID, in: playerView, onHandled: onPlaybackRequestHandled)
        return playerView
    }

    func updateNSView(_ playerView: AVPlayerView, context: Context) {
        if playerView.player !== player {
            playerView.player = player
            session.attachView()
        }
        if let overlay = context.coordinator.overlay, overlay.rootView.appearance != appearance {
            overlay.rootView = SubtitleOverlayView(session: session, appearance: appearance)
        }
        context.coordinator.handle(playbackRequestID, in: playerView, onHandled: onPlaybackRequestHandled)
    }

    static func dismantleNSView(_ playerView: AVPlayerView, coordinator: Coordinator) {
        coordinator.session?.detachView()
        coordinator.session?.onVideoSizeChange = nil
        playerView.player = nil
        coordinator.session = nil
        coordinator.overlay = nil
    }

    @MainActor
    final class Coordinator {
        weak var session: PlaybackSession?
        weak var overlay: SubtitleOverlayHost?
        private var handledPlaybackRequestID: UUID?

        func handle(_ playbackRequestID: UUID?, in playerView: AVPlayerView, onHandled: (UUID) -> Void) {
            guard let playbackRequestID, handledPlaybackRequestID != playbackRequestID,
                  let player = playerView.player else { return }
            handledPlaybackRequestID = playbackRequestID
            player.play()
            onHandled(playbackRequestID)
        }
    }
}

/// The same picture as the player's, with no controls and no subtitles, for
/// the system to continue past the safe area. It shows the session's player
/// and never starts, stops or seeks it.
struct PlayerBackdrop: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PictureView {
        let view = PictureView()
        view.pictureLayer.player = player
        return view
    }

    func updateNSView(_ view: PictureView, context: Context) {
        if view.pictureLayer.player !== player { view.pictureLayer.player = player }
    }

    static func dismantleNSView(_ view: PictureView, coordinator: ()) {
        view.pictureLayer.player = nil
    }

    final class PictureView: NSView {
        /// Fitted like the player's picture, so the two lie on top of each other.
        let pictureLayer: AVPlayerLayer = {
            let layer = AVPlayerLayer()
            layer.videoGravity = .resizeAspect
            layer.backgroundColor = NSColor.black.cgColor
            return layer
        }()

        override init(frame: NSRect) {
            super.init(frame: frame)
            layer = pictureLayer
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
