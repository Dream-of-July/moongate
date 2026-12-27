import AppKit
import AVFoundation
import SwiftUI

struct NativeVideoPlayer: NSViewRepresentable {
    let session: PlaybackSession
    /// The session's player, passed in so a new one updates the view.
    let player: AVPlayer
    let appearance: SubtitleOverlayAppearance
    let controls: PlayerControlsModel
    let playbackRequestID: UUID?
    /// The request asks for the beginning, not for where the video was left.
    var playsFromBeginning = false
    var startSeconds: Double?
    var claimSubtitleStart: ((UUID, PlaybackFileIdentity?) -> Bool)?
    let onPlaybackRequestHandled: (UUID) -> Void
    var onFullScreenToggle: (NSWindow) -> Void = { _ in }
    var onClose: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PlayerSurfaceView {
        let view = PlayerSurfaceView(frame: .zero)
        view.install(session: session, appearance: appearance, controls: controls)
        context.coordinator.session = session
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: PlayerSurfaceView, context: Context) {
        view.onFullScreenToggle = onFullScreenToggle
        view.onClose = onClose
        if view.player !== player {
            view.player = player
            session.attachView()
        }
        view.updatePicture(session)
        view.updateAppearance(appearance)
        context.coordinator.handle(
            playbackRequestID, fromBeginning: playsFromBeginning, startSeconds: startSeconds,
            claimSubtitleStart: claimSubtitleStart, in: view, onHandled: onPlaybackRequestHandled
        )
    }

    static func dismantleNSView(_ view: PlayerSurfaceView, coordinator: Coordinator) {
        view.stop()
        coordinator.session?.detachView()
        coordinator.session?.onVideoSizeChange = nil
        coordinator.session?.onSoftwareRendererChange = nil
        coordinator.session = nil
    }

    @MainActor
    final class Coordinator {
        weak var session: PlaybackSession?
        private var handledPlaybackRequestID: UUID?
        private var scheduledSubtitleStart: (requestID: UUID, playerID: ObjectIdentifier)?

        func handle(
            _ playbackRequestID: UUID?, fromBeginning: Bool = false, startSeconds: Double? = nil,
            claimSubtitleStart: ((UUID, PlaybackFileIdentity?) -> Bool)? = nil,
            in playerView: PlayerSurfaceView,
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

/// Only the picture receives these mouse events. SwiftUI hosts the bar and
/// inspector as siblings, and both drawing views pass through their hits.
@MainActor
final class PlayerSurfaceView: NSView {
    let videoLayer = AVPlayerLayer()
    let picture = SoftwareVideoView(frame: .zero)
    private var subtitles: PassthroughHostingView<SubtitleOverlayView>?
    private weak var session: PlaybackSession?
    private var controls: PlayerControlsModel?
    var onFullScreenToggle: (NSWindow) -> Void = { _ in }
    var onClose: () -> Void = {}

    private var statusObservation: NSKeyValueObservation?
    private var voiceOverObservation: NSKeyValueObservation?
    private var readiness: NSKeyValueObservation?
    private var softwareReadiness: NSKeyValueObservation?
    private weak var renderer: SoftwareVideoRenderer?
    private var tracking: NSTrackingArea?
    private var timer: Timer?
    private var single: Timer?
    private var press: (event: NSEvent, visible: Bool)?
    private var clicks = PlayerPictureDoubleClick()
    private var monitor: Any?
    private var cursorHidden = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    var player: AVPlayer? {
        get { videoLayer.player }
        set {
            guard player !== newValue else { return }
            statusObservation = nil
            videoLayer.player = newValue
            if newValue != nil { resetInput() }
            statusObservation = newValue?.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.updatePlayback() }
            }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        videoLayer.videoGravity = .resizeAspect
        layer?.addSublayer(videoLayer)
        picture.frame = bounds
        addSubview(picture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func install(session: PlaybackSession, appearance: SubtitleOverlayAppearance, controls: PlayerControlsModel) {
        self.session = session
        self.controls = controls
        let host = PassthroughHostingView(rootView: SubtitleOverlayView(
            session: session, appearance: appearance, controls: controls
        ))
        host.sizingOptions = []
        // Laid out on the picture itself, whatever the window puts over it.
        host.safeAreaRegions = []
        subtitles = host
        addSubview(host)
        session.onVideoSizeChange = { [weak self] in self?.needsLayout = true }
        session.onSoftwareRendererChange = { [weak self, weak session] in
            if let session { self?.updatePicture(session) }
        }
        readiness = videoLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.updatePlayback() }
        }
        controls.visibilityChanged = { [weak self] in self?.syncChrome() }
        controls.schedule = { [weak self] in self?.schedule($0) }
        needsLayout = true
    }

    func updateAppearance(_ appearance: SubtitleOverlayAppearance) {
        guard let subtitles, subtitles.rootView.appearance != appearance, let session else { return }
        subtitles.rootView = SubtitleOverlayView(session: session, appearance: appearance, controls: controls)
    }

    func updatePicture(_ session: PlaybackSession) {
        picture.show(session.softwareRenderer, covers: session.decodesInSoftware)
        guard renderer !== session.softwareRenderer else { return }
        renderer = session.softwareRenderer
        softwareReadiness = renderer?.displayLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) {
            [weak self] _, _ in Task { @MainActor in self?.updatePlayback() }
        }
        updatePlayback()
    }

    private func updatePlayback() {
        updateReadiness()
        needsLayout = true
        syncChrome()
    }

    private func updateReadiness() {
        let ready = session?.decodesInSoftware == true ? picture.readyRect != nil : videoLayer.isReadyForDisplay
        controls?.playback(hasPicture: ready, playing: player?.timeControlStatus == .playing, now: now)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        picture.frame = bounds
        updateReadiness()
        let rect = SubtitleOverlayFrame.videoRect(
            videoBounds: session?.decodesInSoftware == true ? picture.readyRect : videoLayer.videoRect,
            videoSize: session?.videoSize, in: bounds
        )
        subtitles?.frame = rect
        CATransaction.commit()
        if controls?.bottomLetterbox != rect.minY { controls?.bottomLetterbox = rect.minY }
        if controls?.playerHeight != bounds.height { controls?.playerHeight = bounds.height }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow,
                                                       .inVisibleRect, .enabledDuringMouseDrag], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        guard let window, window.isKeyWindow, window.attachedSheet == nil else { return }
        let point = event.locationInWindow
        controls?.moved(to: window.convertPoint(toScreen: point), now: now)
        controls?.windowButtons(PlayerWindowButtons.contains(point, in: window), now: now)
        syncChrome()
    }

    override func mouseExited(with event: NSEvent) {
        controls?.exited(now: now)
        syncChrome()
    }

    /// The picture holds the keyboard until something else is chosen; with
    /// Keyboard Navigation on, the bar would otherwise take it and never hide.
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let window, let controls else { return }
        let eligible = window.attachedSheet == nil && !controls.menuOpen
            && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        single?.invalidate()
        press = nil
        if clicks.down(count: event.clickCount, eligible: eligible, windowNumber: event.windowNumber,
                       windowIsKey: window.isKeyWindow) {
            onFullScreenToggle(window)
        } else if eligible && event.clickCount == 1 {
            press = (event, controls.isVisible)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let window else { return }
        let start = press.event.locationInWindow, point = event.locationInWindow
        guard hypot(point.x - start.x, point.y - start.y) > 4 else { return }
        cancelClick()
        if !window.styleMask.contains(.fullScreen) { window.performDrag(with: press.event) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { press = nil }
        guard !clicks.up(count: event.clickCount, windowNumber: event.windowNumber),
              let press, let window, window.isKeyWindow, event.window === window,
              bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        let wasVisible = press.visible
        let timer = Timer(timeInterval: NSEvent.doubleClickInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, window.isKeyWindow, window.attachedSheet == nil,
                      !self.clicks.suppressSingle else { return }
                let mouse = NSEvent.mouseLocation
                guard hypot(mouse.x - point.x, mouse.y - point.y) <= 4 else { return }
                self.controls?.click(at: point, wasVisible: wasVisible, now: self.now)
                self.syncChrome()
            }
        }
        single = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelClick() {
        single?.invalidate()
        single = nil
        press = nil
        clicks = PlayerPictureDoubleClick()
    }

    private func schedule(_ deadline: TimeInterval?) {
        timer?.invalidate()
        timer = nil
        guard let deadline, window != nil else { return }
        let next = Timer(timeInterval: max(0, deadline - now), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let controls = self.controls else { return }
                controls.expire(now: self.now)
                if let pending = controls.deadline { self.schedule(pending) }
                self.syncChrome()
            }
        }
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    private func syncChrome() {
        guard let window, let controls else { return }
        let hide = controls.hidesPointer(windowIsKey: window.isKeyWindow && window.attachedSheet == nil)
        if hide != cursorHidden {
            if hide { NSCursor.hide() } else { NSCursor.unhide() }
            cursorHidden = hide
        }
        if !window.styleMask.contains(.fullScreen) {
            PlayerWindowButtons.setVisible(controls.isVisible, in: window)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { stopInput() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, monitor == nil else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification,
                     NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                     NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(windowChanged), name: name, object: window)
        }
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            center.addObserver(self, selector: #selector(menuChanged), name: name, object: nil)
        }
        voiceOverObservation = NSWorkspace.shared.observe(\.isVoiceOverEnabled, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.accessibilityChanged() }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handle(event) == true }
            return consumed ? nil : event
        }
        window.initialFirstResponder = self
        if window.firstResponder === window { window.makeFirstResponder(self) }
        resetInput()
    }

    @objc private func windowChanged(_ note: Notification) {
        switch note.name {
        case NSWindow.willCloseNotification: stopInput()
        case NSWindow.didBecomeKeyNotification: syncPointer()
        default: resetInput()
        }
    }

    private func resetInput() {
        cancelClick()
        session?.finishInterruptedScrub()
        controls?.reset(now: now)
        controls?.isFullScreen = window?.styleMask.contains(.fullScreen) == true
        accessibilityChanged()
        updatePlayback()
        syncPointer()
        schedule(controls?.deadline)
    }

    private func syncPointer() {
        guard let window, window.isKeyWindow, window.attachedSheet == nil else { return }
        let point = window.mouseLocationOutsideOfEventStream
        if bounds.contains(convert(point, from: nil)) {
            controls?.moved(to: window.convertPoint(toScreen: point), now: now)
            controls?.windowButtons(PlayerWindowButtons.contains(point, in: window), now: now)
        }
        syncChrome()
    }

    private func accessibilityChanged() {
        controls?.voiceOver(NSWorkspace.shared.isVoiceOverEnabled, now: now)
        syncChrome()
    }

    @objc private func menuChanged(_ note: Notification) {
        guard let menu = note.object as? NSMenu else { return }
        let tracking = note.name == NSMenu.didBeginTrackingNotification
        if tracking && window?.isKeyWindow != true { return }
        controls?.menu(ObjectIdentifier(menu), tracking: tracking, now: now)
        syncChrome()
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.isKeyWindow, window.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor, let session, session.player === player, let controls else { return false }
        if event.type == .leftMouseDown {
            if controls.isVisible && PlayerWindowButtons.contains(event.locationInWindow, in: window) {
                return PlayerWindowButtons.prepareClick(at: event.locationInWindow, in: window)
            }
            return false
        }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "w" {
            PlayerWindowButtons.reveal(in: window)
        }
        guard let action = PlayerKeys.action(
            keyCode: event.keyCode, modifiers: event.modifierFlags, isRepeat: event.isARepeat,
            responder: PlayerKeys.responder(window.firstResponder), windowIsKey: window.isKeyWindow,
            hasSheet: window.attachedSheet != nil, menuOpen: controls.menuOpen,
            fullScreen: window.styleMask.contains(.fullScreen), barFocus: controls.barFocus
        ) else { return false }
        cancelClick()
        controls.wake(now: now)
        syncChrome()
        switch action {
        case .wake: return false
        case .togglePlayback: session.togglePlayback()
        case .skip(let delta): session.skip(by: delta)
        case .volume(let delta): session.setVolume(session.volume + delta)
        case .mute: session.toggleMute()
        case .fullScreen: onFullScreenToggle(window)
        case .close: onClose()
        }
        return true
    }

    private func stopInput() {
        NotificationCenter.default.removeObserver(self)
        voiceOverObservation = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timer?.invalidate()
        timer = nil
        cancelClick()
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        if let window { PlayerWindowButtons.reveal(in: window) }
    }

    func stop() {
        stopInput()
        controls?.visibilityChanged = nil
        controls?.schedule = nil
        controls = nil
        readiness = nil
        softwareReadiness = nil
        picture.show(nil, covers: false)
        player = nil
        session = nil
    }
}
