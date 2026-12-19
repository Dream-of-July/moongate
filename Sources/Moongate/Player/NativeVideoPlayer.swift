import AVKit
import SwiftUI

/// AVKit's player with the system controls, showing the session's player and
/// its soft subtitle. It stops when the view goes away (the player window
/// closing), and an explicit Play request starts playback exactly once, where
/// the video was left or from the beginning.
struct NativeVideoPlayer: NSViewRepresentable {
    let session: PlaybackSession
    /// The session's player, passed in so a new one updates the view.
    let player: AVPlayer
    let appearance: SubtitleOverlayAppearance
    /// Where the pointer is over the player, for the subtitle and for the
    /// window's own controls, which show and hide with AVKit's.
    let chrome: PlayerChrome
    let playbackRequestID: UUID?
    /// The request asks for the beginning, not for where the video was left.
    var playsFromBeginning = false
    var startSeconds: Double?
    let onPlaybackRequestHandled: (UUID) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let playerView = OwnedPicturePlayerView(frame: .zero)
        Self.configure(playerView)
        playerView.player = player

        let session = session
        let host = SubtitleOverlayHost(
            playerView: playerView, session: session, appearance: appearance, chrome: chrome,
            videoSize: { [weak session] in session?.videoSize }
        )
        // AVKit may not have an overlay until layout. Our picture, captions
        // and their click recognizers belong to the outer player meanwhile.
        let surface = PictureSurface(frame: .zero)
        let picture = SoftwareVideoView(frame: surface.bounds)
        host.frame = surface.bounds
        surface.addSubview(picture)
        surface.addSubview(host)
        surface.onClick = { [weak host] point, wasShown in host?.toggleControls(at: point, wasShown: wasShown) }
        surface.isShowingControls = { [weak session, weak chrome] in
            chrome?.controlsShown(isPlaying: session?.isPlaying ?? false)
        }
        host.setPictureControlsHidden = { [weak playerView, weak surface] hidden in
            guard let playerView, let surface else { return }
            surface.showControls(!hidden, on: playerView)
        }
        playerView.installPictureSurface(surface)
        session.onVideoSizeChange = { [weak host] in host?.needsLayout = true }
        session.onSoftwareRendererChange = { [weak session, weak picture] in
            guard let session else { return }
            picture?.show(session.softwareRenderer, covers: session.decodesInSoftware)
        }
        context.coordinator.picture = picture
        Self.configureSoftwarePicture(playerView, coordinator: context.coordinator, session: session)
        session.attachView()
        context.coordinator.session = session
        context.coordinator.overlay = host
        context.coordinator.watchInput(in: playerView)
        context.coordinator.handle(
            playbackRequestID, fromBeginning: playsFromBeginning, startSeconds: startSeconds,
            in: playerView, onHandled: onPlaybackRequestHandled
        )
        return playerView
    }

    func updateNSView(_ playerView: AVPlayerView, context: Context) {
        if playerView.player !== player {
            playerView.player = player
            session.attachView()
        }
        (playerView as? OwnedPicturePlayerView)?.reconcilePictureSurface()
        Self.configureSoftwarePicture(playerView, coordinator: context.coordinator, session: session)
        if let overlay = context.coordinator.overlay, overlay.rootView.appearance != appearance {
            overlay.rootView = SubtitleOverlayView(session: session, appearance: appearance, chrome: overlay.chrome)
        }
        context.coordinator.handle(
            playbackRequestID, fromBeginning: playsFromBeginning, startSeconds: startSeconds,
            in: playerView, onHandled: onPlaybackRequestHandled
        )
    }

    /// The system's floating bar, with its speed menu. Now Playing is the
    /// page's own (`NowPlayingController`), with the library's title and cover.
    ///
    /// No Picture in Picture in 1.0: the subtitles are drawn over the player
    /// in this window, and the small window shows the bare video without
    /// them. Why, and the plan for later: docs/exec-plans/2026-12-15-pip-subtitles.md.
    ///
    /// No sharing button either: AVKit would share the file it plays, the
    /// clean original without subtitles, while Share everywhere else (File ▸
    /// Share…, in this window too) sends the library's main result. Nor its
    /// full-screen button: it would take the bare player to full screen
    /// without the window's own controls; the window itself goes full screen.
    static func configure(_ playerView: AVPlayerView) {
        playerView.controlsStyle = .floating
        playerView.videoGravity = .resizeAspect
        playerView.updatesNowPlayingInfoCenter = false
        playerView.allowsPictureInPicturePlayback = false
        playerView.showsSharingServiceButton = false
        playerView.showsFullScreenToggleButton = false
    }

    /// The picture the app draws itself (TV4), over the system's. AirPlay
    /// video is off for it in the session.
    static func configureSoftwarePicture(_ playerView: AVPlayerView, coordinator: Coordinator, session: PlaybackSession) {
        coordinator.picture?.show(session.softwareRenderer, covers: session.decodesInSoftware)
    }

    static func dismantleNSView(_ playerView: AVPlayerView, coordinator: Coordinator) {
        coordinator.stopWatchingInput()
        coordinator.session?.detachView()
        coordinator.session?.onVideoSizeChange = nil
        coordinator.session?.onSoftwareRendererChange = nil
        coordinator.picture?.show(nil, covers: false)
        (playerView as? OwnedPicturePlayerView)?.removePictureSurface()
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
        private var handledPlaybackRequestID: UUID?
        private var inputMonitor: Any?

        /// One window-scoped monitor. Movement wakes the controls before
        /// the next click; only Space and clicks on completely hidden window
        /// buttons may be consumed. Sheets and popovers have their own windows.
        func watchInput(in playerView: AVPlayerView) {
            stopWatchingInput()
            let events: NSEvent.EventTypeMask = [.keyDown, .mouseMoved, .leftMouseDown]
            inputMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self, weak playerView] event in
                let eventWindow = event.window.map(ObjectIdentifier.init)
                let type = event.type
                if type != .keyDown {
                    let point = event.locationInWindow
                    let consumed = MainActor.assumeIsolated { () -> Bool in
                        guard let host = self?.overlay, let window = host.window,
                              eventWindow == ObjectIdentifier(window), window.attachedSheet == nil,
                              window.isVisible, !host.isHiddenOrHasHiddenAncestor, !host.chrome.menuIsOpen
                        else { return false }
                        if type == .leftMouseDown, !PlayerWindowButtons.revealIfHidden(at: point, in: window) {
                            return false
                        }
                        host.samplePointer(at: point, in: window)
                        return type == .leftMouseDown
                    }
                    return consumed ? nil : event
                }
                // AppKit disables performClose while the red light is faded.
                // Restore it before menu validation. The menu keeps the shortcut.
                if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
                   event.charactersIgnoringModifiers?.lowercased() == "w" {
                    MainActor.assumeIsolated {
                        if let window = playerView?.window, eventWindow == ObjectIdentifier(window),
                           window.isKeyWindow, window.attachedSheet == nil {
                            PlayerWindowButtons.reveal(in: window)
                        }
                    }
                    return event
                }
                let keyCode = event.keyCode, modifiers = event.modifierFlags, isRepeat = event.isARepeat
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

        func stopWatchingInput() {
            if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
            inputMonitor = nil
        }

        func handle(
            _ playbackRequestID: UUID?, fromBeginning: Bool = false, startSeconds: Double? = nil,
            in playerView: AVPlayerView,
            onHandled: (UUID) -> Void
        ) {
            guard let playbackRequestID, handledPlaybackRequestID != playbackRequestID,
                  let player = playerView.player else { return }
            handledPlaybackRequestID = playbackRequestID
            if let session, session.player === player {
                // The session plays once the start position is set.
                if let startSeconds { session.seek(to: startSeconds) }
                session.startPlayback(fromBeginning: fromBeginning)
            } else {
                if let startSeconds { player.seek(to: CMTime(seconds: startSeconds, preferredTimescale: 600)) }
                else if fromBeginning { player.seek(to: .zero) }
                player.play()
            }
            onHandled(playbackRequestID)
        }
    }
}

/// Keep one content surface even if AVKit does not yet have an overlay.
@MainActor
final class PlayerPictureSurfaceOwner {
    private var surface: NSView?

    func install(_ newSurface: NSView, in overlay: NSView?) {
        if surface !== newSurface { remove() }
        surface = newSurface
        reconcile(in: overlay)
    }

    func reconcile(in overlay: NSView?) {
        guard let surface, let overlay, surface.superview !== overlay else { return }
        surface.frame = overlay.bounds
        overlay.addSubview(surface)
    }

    func remove() {
        let previous = surface
        surface = nil
        previous?.removeFromSuperview()
    }
}

private final class OwnedPicturePlayerView: AVPlayerView {
    private let pictureOwner = PlayerPictureSurfaceOwner()

    func installPictureSurface(_ surface: NSView) {
        pictureOwner.install(surface, in: contentOverlayView)
    }

    func reconcilePictureSurface() {
        pictureOwner.reconcile(in: contentOverlayView)
    }

    func removePictureSurface() {
        pictureOwner.remove()
    }

    override func layout() {
        super.layout()
        reconcilePictureSurface()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reconcilePictureSurface()
    }
}

/// The content overlay is below AVKit's controls. AppKit routes clicks on
/// those controls and on the window's SwiftUI buttons to them directly.
private final class PictureSurface: NSView, NSGestureRecognizerDelegate {
    var onClick: ((CGPoint, Bool?) -> Void)?
    var isShowingControls: (() -> Bool?)?
    private var shownAtMouseDown: Bool?
    private let single = NSClickGestureRecognizer()
    private let double = NSClickGestureRecognizer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizingMask = [.width, .height]
        single.target = self
        single.action = #selector(toggleControls)
        single.delegate = self
        double.target = self
        double.action = #selector(toggleFullScreen)
        double.numberOfClicksRequired = 2
        addGestureRecognizer(single)
        addGestureRecognizer(double)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // The idle timer may expire while AppKit waits for a second click.
    // Apply the user's choice to the controls they actually clicked on.
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        if gestureRecognizer === single, event.type == .leftMouseDown {
            shownAtMouseDown = isShowingControls?()
        }
        return true
    }

    // Honor the user's system double-click interval. A double click never
    // fires the first click's action, even on the way out of full screen.
    func gestureRecognizer(_ recognizer: NSGestureRecognizer,
                           shouldRequireFailureOf other: NSGestureRecognizer) -> Bool {
        recognizer === single && other === double
    }

    @objc private func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    @objc private func toggleControls() {
        guard let window, window.isKeyWindow else { return }
        let point = window.convertPoint(toScreen: convert(single.location(in: self), to: nil))
        // The pointer may already have left for another control while
        // AppKit waited for the second click. Don't hide it under the hand.
        guard PlayerChrome.isAtClick(NSEvent.mouseLocation, point) else { return }
        onClick?(point, shownAtMouseDown)
    }

    // Click recognizers defer mouseDown until a drag rules out a click.
    // Hand that original event to AppKit so the picture still moves the window.
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        window.performDrag(with: event)
    }

    // AVKit handles normal hover and automatic fading. Change the style only
    // for a deliberate click or to clear that override. A click on an already
    // faded floating bar needs a fresh pane, without replacing the AVPlayer.
    func showControls(_ show: Bool, on playerView: AVPlayerView) {
        if playerView.controlsStyle != .none { playerView.controlsStyle = .none }
        if show {
            playerView.controlsStyle = .floating
            if window?.isKeyWindow == true { NSCursor.setHiddenUntilMouseMoves(false) }
        }
        (playerView as? OwnedPicturePlayerView)?.reconcilePictureSurface()
    }
}
