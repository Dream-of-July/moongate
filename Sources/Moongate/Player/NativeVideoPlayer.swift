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
    var claimSubtitleStart: ((UUID, PlaybackFileIdentity?) -> Bool)?
    let onPlaybackRequestHandled: (UUID) -> Void
    var onFullScreenToggle: (NSWindow) -> Void = { _ in }
    /// No auto-hide unless the owning window supplies its native transition state.
    var isWindowTransitioning: ((NSWindow) -> Bool?)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let playerView = PlayerVideoView(frame: .zero)
        Self.configure(playerView)
        playerView.player = player

        let session = session
        let host = SubtitleOverlayHost(
            playerView: playerView, session: session, appearance: appearance, chrome: chrome,
            videoSize: { [weak session] in session?.videoSize }
        )
        // The picture the app draws itself (TV4), under the subtitles.
        let picture = SoftwareVideoView(frame: .zero)
        let surface = PictureSurface(frame: .zero)
        picture.autoresizingMask = [.width, .height]
        surface.addSubview(picture)
        surface.addSubview(host)
        playerView.install(surface)
        playerView.onPictureClick = { [weak host] point, wasShown in host?.toggleControls(at: point, wasShown: wasShown) }
        playerView.onFullScreenToggle = onFullScreenToggle
        playerView.isWindowTransitioning = isWindowTransitioning
        playerView.isShowingControls = { [weak session, weak chrome] in
            chrome?.controlsShown(isPlaying: session?.isPlaying ?? false)
        }
        host.setPictureControlsHidden = { [weak playerView] hidden, refreshVisible in
            playerView?.showFloatingControls(!hidden, refreshVisible: refreshVisible)
        }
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
            claimSubtitleStart: claimSubtitleStart,
            in: playerView, onHandled: onPlaybackRequestHandled
        )
        return playerView
    }

    func updateNSView(_ playerView: AVPlayerView, context: Context) {
        if playerView.player !== player {
            playerView.player = player
            session.attachView()
        }
        Self.configureSoftwarePicture(playerView, coordinator: context.coordinator, session: session)
        if let playerView = playerView as? PlayerVideoView {
            playerView.onFullScreenToggle = onFullScreenToggle
            playerView.isWindowTransitioning = isWindowTransitioning
            playerView.reconcilePictureSurface()
        }
        if let overlay = context.coordinator.overlay, overlay.rootView.appearance != appearance {
            overlay.rootView = SubtitleOverlayView(session: session, appearance: appearance, chrome: overlay.chrome)
        }
        context.coordinator.handle(
            playbackRequestID, fromBeginning: playsFromBeginning, startSeconds: startSeconds,
            claimSubtitleStart: claimSubtitleStart,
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
        (playerView as? PlayerVideoView)?.removePictureSurface()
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
        private var scheduledSubtitleStart: (requestID: UUID, playerID: ObjectIdentifier)?
        private var inputMonitor: Any?
        private var idleTransportTimer: Timer?
        private var idleTransportPolicy = IdleTransportPolicy<NSPoint>()
        /// This AVKit renderer lost its software overlay on a style change.
        /// Do not keep trying to hide its controls and briefly blank the film.
        private weak var softwareIdleRefused: SoftwareVideoRenderer?
        private var protectMouseDispatchUntil: TimeInterval = 0

        /// Only the stable player/coordinator owns auto-hide and wake. AVKit
        /// may detach our SubtitleOverlayHost while rebuilding stock chrome.
        private func watchIdleTransport(in player: PlayerVideoView) {
            let timer = Timer(timeInterval: ControlBarPointer.sampleSeconds, repeats: true) {
                [weak self, weak player] _ in
                MainActor.assumeIsolated {
                    if let player { self?.syncIdleTransport(in: player) }
                }
            }
            idleTransportTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func syncIdleTransport(in player: PlayerVideoView, keyboardWake: Bool = false) {
            let now = ProcessInfo.processInfo.systemUptime
            guard let host = overlay, let session else {
                if !keyboardWake { player.setIdleTransportHidden(false) }
                return
            }
            let chrome = host.chrome
            // A native control rebuild must pass this gate even for Tab;
            // passing the unchanged key event through never needs permission.
            guard let window = player.window,
                  NativeWindowTransportOwnership.permitsStyleChange(
                    pressedMouse: NSEvent.pressedMouseButtons != 0,
                    waitingForClick: now < protectMouseDispatchUntil,
                    keyboardWake: keyboardWake,
                    windowTransition: player.isWindowTransitioning?(window)) else {
                idleTransportPolicy.suspend()
                return
            }
            let ownsVisibleWindow = window.isKeyWindow && window.isVisible
                && !window.isMiniaturized && window.attachedSheet == nil
                && NSApplication.shared.isActive && !player.isHiddenOrHasHiddenAncestor
            let activePlayer = session.player
            let ownsCurrentPlayer = activePlayer != nil && player.player === activePlayer
            let mayReveal = NativeWindowTransportOwnership.permitsOwnerReveal(
                ownsVisibleWindow: ownsVisibleWindow, ownsCurrentPlayer: ownsCurrentPlayer,
                menuOpen: chrome.menuIsOpen)
            if keyboardWake {
                // This may synchronously put AVKit's stock controls back for a
                // manually hidden player. Do it before ordinary Tab traversal,
                // but never before validating the current native owner above.
                guard mayReveal else { return }
                host.wakeForKeyboardNavigation()
            }
            if chrome.pictureControlsHidden {
                // Only accessibility can override a remaining manual hide.
                // The stable owner works even if AVKit detached the caption host.
                idleTransportPolicy.suspend()
                if mayReveal, NSWorkspace.shared.isVoiceOverEnabled {
                    host.syncVoiceOver(true, restoreManualHidden: true)
                }
                return
            }
            guard ownsVisibleWindow, ownsCurrentPlayer, let activePlayer, session.isPlaying else {
                applyIdleTransport(idleTransportPolicy.resumeStock(isHidden: player.isIdleTransportHidden), to: player)
                return
            }

            let pictureInWindow: NSRect
            let software: SoftwareVideoRenderer?
            if session.decodesInSoftware {
                // AVKit does not draw this track; neither its native picture
                // rectangle nor its ready flag certifies the mounted image here.
                guard !session.holdsPlaybackForPicture, session.heldSeekTarget == nil, activePlayer.rate > 0,
                      let renderer = session.softwareRenderer, softwareIdleRefused !== renderer else {
                    applyIdleTransport(idleTransportPolicy.resumeStock(isHidden: player.isIdleTransportHidden), to: player)
                    return
                }
                guard let picture, picture.isDescendant(of: player),
                      let rect = picture.transportPictureRect(for: renderer, in: window) else {
                    if player.isIdleTransportHidden { softwareIdleRefused = renderer }
                    applyIdleTransport(idleTransportPolicy.resumeStock(isHidden: player.isIdleTransportHidden), to: player)
                    return
                }
                pictureInWindow = rect
                software = renderer
            } else {
                guard player.isReadyForDisplay, activePlayer.timeControlStatus == .playing else {
                    applyIdleTransport(idleTransportPolicy.resumeStock(isHidden: player.isIdleTransportHidden), to: player)
                    return
                }
                pictureInWindow = player.convert(player.videoBounds, to: nil)
                software = nil
            }

            let at = window.mouseLocationOutsideOfEventStream
            guard pictureInWindow.contains(at), !PlayerWindowButtons.contains(at, in: window) else {
                applyIdleTransport(idleTransportPolicy.resumeStock(isHidden: player.isIdleTransportHidden), to: player)
                return
            }
            let screenPoint = window.convertPoint(toScreen: at)
            // If the stock bar itself owns focus, or its hit is not certified
            // as picture, leave it alone. No AVKit private class/property.
            let protected = keyboardWake || chrome.menuIsOpen || chrome.holdsTransport
                || chrome.pointerOverTransport || chrome.pointerOverWindowButtons || chrome.keyboardControls
                || chrome.accessibleControls || NSWorkspace.shared.isVoiceOverEnabled
                || player.hasNativeControlFocus(in: window)
            let change = idleTransportPolicy.sample(
                at: screenPoint, now: now, restSeconds: NativeTransportIdleDelay.seconds,
                isHidden: player.isIdleTransportHidden, protected: protected, keyboardWake: keyboardWake,
                canCertifyPicture: player.canHideTransport(at: at),
                chromeShown: chrome.controlsShown(isPlaying: true)
            )
            applyIdleTransport(change, to: player, software: software)
        }

        private func applyIdleTransport(_ change: IdleTransportPolicy<NSPoint>.Change, to player: PlayerVideoView,
                                        software: SoftwareVideoRenderer? = nil) {
            switch change {
            case .unchanged: break
            case .hide:
                player.setIdleTransportHidden(true)
                // The public AVKit overlay can be replaced by a style change.
                // If the owned display layer is no longer mounted, restore the
                // native bar in this turn rather than leave a black picture.
                if let software {
                    guard let window = player.window, let picture, picture.isDescendant(of: player),
                          picture.transportPictureRect(for: software, in: window) != nil else {
                        softwareIdleRefused = software
                        idleTransportPolicy.suspend()
                        player.setIdleTransportHidden(false)
                        return
                    }
                }
            case .show: player.setIdleTransportHidden(false)
            }
        }

        /// One window-scoped monitor. Movement wakes the controls before
        /// the next click; only Space and clicks on completely hidden window
        /// buttons may be consumed. Sheets and popovers have their own windows.
        func watchInput(in playerView: AVPlayerView) {
            stopWatchingInput()
            if let stablePlayer = playerView as? PlayerVideoView { watchIdleTransport(in: stablePlayer) }
            let events: NSEvent.EventTypeMask = [.keyDown, .mouseMoved, .leftMouseDown, .leftMouseUp]
            inputMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self, weak playerView] event in
                let eventWindow = event.window.map(ObjectIdentifier.init)
                let type = event.type
                if type != .keyDown {
                    let point = event.locationInWindow
                    let consumed = MainActor.assumeIsolated { () -> Bool in
                        if let stable = playerView as? PlayerVideoView,
                           stable.handleDoubleClick(event, mayBegin: stable.window?.isVisible == true
                               && !stable.isHiddenOrHasHiddenAncestor && self?.overlay?.chrome.menuIsOpen == false) {
                            return true
                        }
                        guard let host = self?.overlay, let playerView, let window = playerView.window,
                              eventWindow == ObjectIdentifier(window), window.attachedSheet == nil,
                              window.isVisible, !playerView.isHiddenOrHasHiddenAncestor, !host.chrome.menuIsOpen
                        else { return false }
                        (playerView as? PlayerVideoView)?.reconcilePictureSurface()
                        guard host.window === window, !host.isHiddenOrHasHiddenAncestor else { return false }
                        if type == .leftMouseDown || type == .leftMouseUp {
                            self?.protectMouseDispatchUntil =
                                ProcessInfo.processInfo.systemUptime + NSEvent.doubleClickInterval
                        }
                        if type == .leftMouseDown {
                            let revealOnly = PlayerWindowButtons.prepareClick(at: point, in: window)
                            if !revealOnly {
                                (playerView as? PlayerVideoView)?.capturePicturePress(event)
                                host.beginTransportPress(at: point)
                            }
                            host.samplePointer(at: point, in: window)
                            return revealOnly
                        }
                        if type == .leftMouseUp { host.endTransportPress() }
                        host.samplePointer(at: point, in: window)
                        if type == .mouseMoved, let stablePlayer = playerView as? PlayerVideoView {
                            self?.syncIdleTransport(in: stablePlayer)
                        }
                        return false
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
                if keyCode == 48 && modifiers.intersection([.command, .control]).isEmpty && !isRepeat {
                    // Tab/Shift-Tab wakes the native controls without stealing focus traversal.
                    MainActor.assumeIsolated {
                        guard let stablePlayer = playerView as? PlayerVideoView, let window = stablePlayer.window,
                              eventWindow == ObjectIdentifier(window), window.isKeyWindow else { return }
                        self?.syncIdleTransport(in: stablePlayer, keyboardWake: true)
                    }
                    return event
                }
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
            idleTransportTimer?.invalidate()
            idleTransportTimer = nil
            idleTransportPolicy.suspend()
            softwareIdleRefused = nil
            protectMouseDispatchUntil = 0
        }

        func handle(
            _ playbackRequestID: UUID?, fromBeginning: Bool = false, startSeconds: Double? = nil,
            claimSubtitleStart: ((UUID, PlaybackFileIdentity?) -> Bool)? = nil,
            in playerView: AVPlayerView,
            onHandled: (UUID) -> Void
        ) {
            guard let playbackRequestID, let player = playerView.player else { return }
            if let claimSubtitleStart, let startSeconds {
                let playerID = ObjectIdentifier(player)
                if scheduledSubtitleStart?.requestID == playbackRequestID,
                   scheduledSubtitleStart?.playerID == playerID { return }
                guard let session, session.player === player else { return }
                scheduledSubtitleStart = (playbackRequestID, playerID)
                session.startPlaybackAtSubtitleMatch(startSeconds) { [weak session] in
                    claimSubtitleStart(playbackRequestID, session?.openIdentity)
                }
                return
            }
            guard handledPlaybackRequestID != playbackRequestID else { return }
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

/// Classifies a system double click only after the first down was also in
/// this picture. Another window, the inspector or a native button resets it.
struct PlayerPictureDoubleClick {
    private var firstWindow: Int?
    private var consumedDownWindowNumber: Int?
    // Scoped to the physical pair, never a time-based ban on the next click.
    private(set) var suppressSingle = false

    mutating func down(count: Int, eligible: Bool, windowNumber: Int, windowIsKey: Bool) -> Bool {
        consumedDownWindowNumber = nil
        if count == 1 { suppressSingle = false }
        // Native first-mouse activation can happen between the first and second
        // downs. Record geometry on the first; only toggle in the key window.
        let consumes = count == 2 && eligible && windowIsKey && firstWindow == windowNumber
        firstWindow = count == 1 && eligible ? windowNumber : nil
        if consumes {
            consumedDownWindowNumber = windowNumber
            suppressSingle = true
        }
        return consumes
    }

    mutating func up(count: Int, windowNumber: Int) -> Bool {
        // Always clear stale capture even if fullscreen changed the event
        // window. Never consume an up owned by another window.
        defer { consumedDownWindowNumber = nil }
        return count == 2 && consumedDownWindowNumber == windowNumber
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

/// AVKit owns and may replace its optional overlay during first layout,
/// player attachment, and controls-style changes. Own our surface in the
/// stable outer view, then mount it only in AVKit's public overlay.
final class PlayerVideoView: AVPlayerView, NSGestureRecognizerDelegate {
    private(set) weak var pictureSurface: PictureSurface?
    private let pictureOwner = PlayerPictureSurfaceOwner()
    var onPictureClick: ((CGPoint, Bool?) -> Void)?
    var onFullScreenToggle: ((NSWindow) -> Void)?
    var isWindowTransitioning: ((NSWindow) -> Bool?)?
    private(set) var isIdleTransportHidden = false
    var isShowingControls: (() -> Bool?)?
    private var shownAtMouseDown: Bool?
    private var pictureClicks = PlayerPictureDoubleClick()
    private let single = NSClickGestureRecognizer()
    private let double = NSClickGestureRecognizer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        single.target = self
        single.action = #selector(toggleControls)
        single.delegate = self
        single.delaysPrimaryMouseButtonEvents = true
        // AppKit defers the normal single-click action until this recognizer
        // fails. The monitor owns the *action* for a double before dispatch.
        double.target = self
        double.action = #selector(ignoreNativeDouble)
        double.numberOfClicksRequired = 2
        double.delegate = self
        addGestureRecognizer(single)
        addGestureRecognizer(double)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Keep this route's identity stable even while AVKit rebuilds its own
    /// overlay. An unclassified child is never a licence to take clicks
    /// from a floating slider, popup, Live Text, or another native control.
    static func isPlainPictureHit(_ hit: NSView?, player: NSView, surface: NSView?,
                                  overlay: NSView?, insideVideo: Bool = false,
                                  playing: AVPlayer? = nil) -> Bool {
        guard let hit else { return false }
        if let surface, let overlay, surface.superview === overlay,
           hit === surface || hit.isDescendant(of: surface) { return true }
        if hit === player { return true }
        if hit === overlay, insideVideo { return true }
        // Before AVKit exposes the overlay, allow an evidenced video-rendering
        // descendant, not an arbitrary native child. Do not depend on internal
        // class names or assume that every view in videoBounds is the picture.
        guard insideVideo, let playing else { return false }
        var node: NSView? = hit
        var videoLayer = false
        while let view = node, view !== player {
            if view is NSControl || view is NSTextView { return false }
            if let layer = view.layer as? AVPlayerLayer, layer.player === playing { videoLayer = true }
            node = view.superview
        }
        return node === player && videoLayer
    }

    private func pictureAccepts(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil,
              let parent = superview else { return false }
        let point = event.locationInWindow
        guard !PlayerWindowButtons.contains(point, in: window),
              let content = window.contentView,
              let top = content.hitTest(content.superview?.convert(point, from: nil) ?? point),
              top === self || top.isDescendant(of: self) else { return false }
        return Self.isPlainPictureHit(hitTest(parent.convert(point, from: nil)), player: self,
                                     surface: pictureSurface, overlay: contentOverlayView,
                                     insideVideo: videoBounds.contains(convert(point, from: nil)), playing: player)
    }

    /// The window monitor runs before AVKit dispatch. Both down events must
    /// belong to this live picture (not the inspector, a menu, or transport).
    /// Keep the first single on the normal path so dragging still works.
    func handleDoubleClick(_ event: NSEvent, mayBegin: Bool) -> Bool {
        if event.type == .leftMouseUp {
            return pictureClicks.up(count: event.clickCount, windowNumber: event.windowNumber)
        }
        guard event.type == .leftMouseDown else { return false }
        let eligible = mayBegin && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            && pictureAccepts(event)
        guard pictureClicks.down(count: event.clickCount, eligible: eligible,
                                 windowNumber: event.windowNumber, windowIsKey: window?.isKeyWindow == true),
              let window, let onFullScreenToggle else { return false }
        onFullScreenToggle(window)
        return true
    }

    // Capture before the same mouse-down wakes idle controls. AppKit may ask
    // its delegate again on mouse-up, where it must be free to finish.
    func capturePicturePress(_ event: NSEvent) {
        guard event.type == .leftMouseDown, event.clickCount == 1 else { return }
        shownAtMouseDown = pictureAccepts(event) ? isShowingControls?() : nil
    }

    func gestureRecognizer(_ recognizer: NSGestureRecognizer,
                           shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown || event.type == .leftMouseUp else { return false }
        return pictureAccepts(event)
    }

    func gestureRecognizer(_ recognizer: NSGestureRecognizer,
                           shouldRequireFailureOf other: NSGestureRecognizer) -> Bool {
        recognizer === single && other === double
    }

    // While our picture double-click is eligible it gets first refusal;
    // do not make controls wait for a recognizer which cannot begin on them.
    func gestureRecognizer(_ recognizer: NSGestureRecognizer,
                           shouldBeRequiredToFailBy other: NSGestureRecognizer) -> Bool {
        guard recognizer === double, other !== single,
              other is NSClickGestureRecognizer, let owner = other.view else { return false }
        return owner === self || owner.isDescendant(of: self)
    }

    @objc private func ignoreNativeDouble() {} // monitor has sole toggle ownership

    @objc private func toggleControls() {
        guard !pictureClicks.suppressSingle,
              let window, window.isKeyWindow else { return }
        let point = window.convertPoint(toScreen: convert(single.location(in: self), to: nil))
        guard PlayerChrome.isAtClick(NSEvent.mouseLocation, point) else { return }
        onPictureClick?(point, shownAtMouseDown)
    }

    func install(_ surface: PictureSurface) {
        pictureSurface = surface
        pictureOwner.install(surface, in: contentOverlayView)
    }

    func reconcilePictureSurface() {
        pictureOwner.reconcile(in: contentOverlayView)
    }

    override func layout() {
        super.layout()
        reconcilePictureSurface()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reconcilePictureSurface()
    }

    func removePictureSurface() {
        pictureSurface = nil
        pictureOwner.remove()
    }

    /// Idempotent public AVKit style switch; existing stock buttons and
    /// window gestures are not replaced. This flag tracks only automatic idle.
    func setIdleTransportHidden(_ hidden: Bool) {
        guard isIdleTransportHidden != hidden else { return }
        isIdleTransportHidden = hidden
        controlsStyle = hidden ? .none : .floating
        reconcilePictureSurface()
    }

    func hasNativeControlFocus(in window: NSWindow) -> Bool {
        guard let view = window.firstResponder as? NSView, view !== self,
              view.isDescendant(of: self) else { return false }
        return !Self.isPlainPictureHit(view, player: self, surface: pictureSurface,
                                       overlay: contentOverlayView, playing: player)
    }

    func canHideTransport(at point: NSPoint) -> Bool {
        guard let parent = superview else { return false }
        return Self.isPlainPictureHit(hitTest(parent.convert(point, from: nil)), player: self,
                                      surface: pictureSurface, overlay: contentOverlayView,
                                      insideVideo: videoBounds.contains(convert(point, from: nil)),
                                      playing: player)
    }

    func showFloatingControls(_ show: Bool, refreshVisible: Bool = true) {
        // Accessibility can restore logical visibility without replacing
        // native controls (or their first responder) that are already present.
        isIdleTransportHidden = false
        if show && !refreshVisible {
            if controlsStyle != .floating {
                controlsStyle = .floating
                reconcilePictureSurface()
            }
            if window?.isKeyWindow == true { NSCursor.setHiddenUntilMouseMoves(false) }
            return
        }
        // Ordinary manual/keyboard/pointer behavior deliberately refreshes.
        if controlsStyle != .none { controlsStyle = .none }
        if show {
            controlsStyle = .floating
            if window?.isKeyWindow == true { NSCursor.setHiddenUntilMouseMoves(false) }
        }
        reconcilePictureSurface()
    }
}

/// The content overlay is below AVKit's controls. AppKit routes clicks on
/// those controls and on the window's SwiftUI buttons to them directly.
final class PictureSurface: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Click recognizers defer mouseDown until a drag rules out a click.
    // Hand that original event to AppKit so the picture still moves the window.
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        window.performDrag(with: event)
    }

}
