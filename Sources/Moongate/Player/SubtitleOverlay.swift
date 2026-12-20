import AppKit
import AVFoundation
import AVKit
import MoongateCore
import SwiftUI
import Synchronization

/// The subtitle settings the burned video uses, applied to soft subtitles.
struct SubtitleOverlayAppearance: Equatable, Sendable {
    var fontScale: Double = 1.0
    var alignment: Int = SubtitleLayout.bottomAlignment
    var colorBGRHex: String = "FFFFFF"

    init(fontScale: Double = 1.0, alignment: Int = SubtitleLayout.bottomAlignment, colorBGRHex: String = "FFFFFF") {
        self.fontScale = fontScale
        self.alignment = alignment
        self.colorBGRHex = colorBGRHex
    }

    init(settings: AppSettings) {
        self.init(
            fontScale: settings.subtitleFontScale.multiplier,
            alignment: settings.subtitlePosition.assAlignment,
            colorBGRHex: settings.subtitleColor.assBGRHex
        )
    }

    /// ASS colours are blue-green-red: "00FFFF" is yellow.
    var fillRGB: (red: Double, green: Double, blue: Double) {
        let hex = colorBGRHex.count == 6 ? colorBGRHex : "FFFFFF"
        func channel(_ offset: Int) -> Double {
            let start = hex.index(hex.startIndex, offsetBy: offset)
            let end = hex.index(start, offsetBy: 2)
            return Double(Int(hex[start ..< end], radix: 16) ?? 255) / 255
        }
        return (channel(4), channel(2), channel(0))
    }
}

/// Soft subtitles laid out like the burned ones, in points for the picture as
/// drawn on screen. Pure, so the size math is tested without a window.
struct SubtitleOverlayFrame: Equatable {
    struct Line: Equatable {
        let role: SubtitleLayout.LineRole
        let text: String
        let fontName: String
        let pointSize: Double
        let outlineWidth: Double
        let fillOpacity: Double
        let outlineOpacity: Double
    }

    let lines: [Line]
    let horizontalMargin: Double
    let verticalMargin: Double
    let alignsTop: Bool

    /// nil when there is nothing to draw. `glossedTranslation` is the cue's
    /// translation with a term's explanation in it; it takes the place of the
    /// translation where one is shown, and changes nothing else.
    static func make(
        cue: SubtitleDocument.Cue?,
        mode: SubtitleDisplayMode,
        appearance: SubtitleOverlayAppearance,
        videoSize: CGSize?,
        renderedSize: CGSize,
        increasedContrast: Bool = false,
        glossedTranslation: String? = nil
    ) -> SubtitleOverlayFrame? {
        guard let cue, mode != .off, renderedSize.width > 0, renderedSize.height > 0 else { return nil }
        let layout = appearance.layout(videoSize: videoSize ?? renderedSize)
        var text = mode.text(for: cue)
        if let glossedTranslation, mode.showsGlosses, cue.shownTranslation != nil, text.translation != nil {
            text.translation = glossedTranslation
        }
        let height = Double(renderedSize.height)
        let lines = layout.lines(translation: text.translation, original: text.original).map { line in
            Line(
                role: line.role,
                text: line.text,
                fontName: line.fontName,
                pointSize: layout.points(Double(line.size), renderedHeight: height)
                    * libassFontSizeScale(fontName: line.fontName),
                // Increase Contrast thickens the outline and drops the fade.
                outlineWidth: layout.points(line.outlineWidth, renderedHeight: height) * (increasedContrast ? 1.6 : 1),
                fillOpacity: increasedContrast ? 1 : line.fillOpacity,
                outlineOpacity: increasedContrast ? 1 : line.outlineOpacity
            )
        }
        guard !lines.isEmpty else { return nil }
        return SubtitleOverlayFrame(
            lines: lines,
            horizontalMargin: layout.points(Double(layout.marginH), renderedHeight: height),
            verticalMargin: layout.points(Double(layout.marginV), renderedHeight: height),
            alignsTop: layout.alignment == SubtitleLayout.topAlignment
        )
    }

    /// libass reads an ASS `Fontsize` as the height of a whole line (the
    /// font's ascent plus descent), not as the em size. PingFang's line is
    /// 1.4 em, so drawing the ASS value as a point size came out 1.4 times
    /// larger than the burned subtitle. Returns em per ASS size unit.
    static func libassFontSizeScale(fontName: String) -> Double {
        if let cached = fontScaleCache.withLock({ $0[fontName] }) { return cached }
        let font = CTFontCreateWithName(fontName as CFString, 100, nil)
        let line = Double(CTFontGetAscent(font) + CTFontGetDescent(font))
        let scale = line > 0 ? 100 / line : 1
        fontScaleCache.withLock { $0[fontName] = scale }
        return scale
    }

    private static let fontScaleCache = Mutex<[String: Double]>([:])

    /// Where the picture is drawn inside `bounds`. The player draws with
    /// `.resizeAspect`, so the aspect-fit rectangle of the picture's size is
    /// exactly AVKit's video bounds, and is never a frame behind while the
    /// window resizes. Before the size is known, AVKit's own bounds are used.
    static func videoRect(videoBounds: CGRect?, videoSize: CGSize?, in bounds: CGRect) -> CGRect {
        if let videoSize, videoSize.width > 0, videoSize.height > 0 {
            return AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
        }
        if let videoBounds, videoBounds.width > 1, videoBounds.height > 1,
           bounds.insetBy(dx: -1, dy: -1).contains(videoBounds) {
            return videoBounds
        }
        return bounds
    }
}

// MARK: - Drawing

/// Everything drawn over the picture: the translations of on-screen text,
/// and the current cue above them. Each layer reads the session on its own,
/// so one changing does not redraw the other.
struct SubtitleOverlayView: View {
    let session: PlaybackSession
    let appearance: SubtitleOverlayAppearance
    /// Where the system's playback bar is; nil keeps the subtitle where it is set.
    var chrome: PlayerChrome? = nil

    var body: some View {
        ZStack {
            ScreenTextLayer(session: session, appearance: appearance)
            SubtitleCueLayer(session: session, appearance: appearance, chrome: chrome)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The current cue. Redrawn only when the cue, the mode, its gloss or the
/// picture's size changes.
struct SubtitleCueLayer: View {
    let session: PlaybackSession
    let appearance: SubtitleOverlayAppearance
    var chrome: PlayerChrome? = nil
    @State private var cueHeight: CGFloat = 0
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            if let frame = SubtitleOverlayFrame.make(
                cue: session.currentCue,
                mode: session.shownMode,
                appearance: appearance,
                videoSize: session.videoSize,
                renderedSize: proxy.size,
                increasedContrast: contrast == .increased,
                glossedTranslation: session.currentGlossedTranslation
            ) {
                let fill = appearance.fillRGB
                let lift = ControlBarClearance.lift(
                    controlsShown: chrome?.controlsShown(isPlaying: session.isPlaying) ?? false,
                    alignsTop: frame.alignsTop,
                    playerHeight: chrome?.playerHeight ?? proxy.size.height,
                    letterbox: chrome?.bottomLetterbox ?? 0,
                    verticalMargin: frame.verticalMargin,
                    bar: chrome?.floatingBarFrame, cueHeight: cueHeight
                )
                VStack(spacing: 0) {
                    ForEach(Array(frame.lines.enumerated()), id: \.offset) { _, line in
                        OutlinedSubtitleLine(line: line, fill: Color(red: fill.red, green: fill.green, blue: fill.blue))
                    }
                }
                .frame(maxWidth: max(0, proxy.size.width - frame.horizontalMargin * 2))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cueHeight = $0 }
                .padding(frame.alignsTop ? .top : .bottom, frame.verticalMargin + lift)
                .frame(
                    maxWidth: .infinity, maxHeight: .infinity,
                    alignment: frame.alignsTop ? .top : .bottom
                )
                .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: lift)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Black outline around the fill, like libass draws `Outline=1`: copies of the
/// glyphs offset around a circle, faded as one layer so overlaps do not darken.
struct OutlinedSubtitleLine: View {
    let line: SubtitleOverlayFrame.Line
    let fill: Color

    var body: some View {
        let text = Text(line.text)
            .font(.custom(line.fontName, fixedSize: line.pointSize))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        ZStack {
            ZStack {
                let offsets = Self.offsets(radius: line.outlineWidth)
                ForEach(offsets.indices, id: \.self) { index in
                    text.foregroundStyle(.black).offset(x: offsets[index].width, y: offsets[index].height)
                }
            }
            .compositingGroup()
            .opacity(line.outlineOpacity)
            text.foregroundStyle(fill).opacity(line.fillOpacity)
        }
    }

    /// Enough directions that the outline has no visible gaps at its width.
    static func offsets(radius: Double) -> [CGSize] {
        guard radius > 0 else { return [] }
        let steps = radius > 2 ? 16 : 8
        var result: [CGSize] = (0 ..< steps).map { step in
            let angle = Double(step) / Double(steps) * 2 * .pi
            return CGSize(width: cos(angle) * radius, height: sin(angle) * radius)
        }
        if radius > 2 {
            result += (0 ..< 8).map { step in
                let angle = Double(step) / 8 * 2 * .pi
                return CGSize(width: cos(angle) * radius / 2, height: sin(angle) * radius / 2)
            }
        }
        return result
    }
}

// MARK: - The playback bar

/// The window buttons and subtitle clearance follow AVKit's automatic
/// visibility. A deliberate click overrides it until the pointer moves.
@MainActor
@Observable
final class PlayerChrome {
    private(set) var pointerInside = false
    private(set) var pointerMovedRecently = false
    fileprivate(set) var pointerOverWindowButtons = false
    @ObservationIgnored private var trackedMenus: Set<ObjectIdentifier> = []
    private(set) var menuIsOpen = false
    private(set) var pointerOverTransport = false
    private(set) var holdsTransport = false
    private(set) var keyboardControls = false
    private(set) var accessibleControls = false
    @ObservationIgnored private var keyboardUntil = Date.distantPast
    private var hiddenAt: CGPoint?
    var pictureControlsHidden: Bool { hiddenAt != nil }
    /// Points between the picture's bottom edge and the player's: the letterbox
    /// the bar may sit in without covering the picture.
    fileprivate(set) var bottomLetterbox: Double = 0
    fileprivate(set) var playerHeight: Double = 0
    /// A displaced AVKit bar, in player coordinates measured from the bottom.
    fileprivate(set) var floatingBarFrame: CGRect?

    @ObservationIgnored private var lastPointer: CGPoint?
    @ObservationIgnored private var lastMoveAt = Date.distantPast
    @ObservationIgnored private var wasPlaying = false

    func controlsShown(isPlaying: Bool) -> Bool {
        !pictureControlsHidden && (menuIsOpen || pointerOverTransport || holdsTransport || keyboardControls || accessibleControls
            || ControlBarClearance.controlsShown(
                pointerInside: pointerInside, movedRecently: pointerMovedRecently, isPlaying: isPlaying
            ))
    }

    func menuTrackingChanged(_ menu: NSMenu, tracking: Bool, now: Date = Date()) {
        if tracking { trackedMenus.insert(ObjectIdentifier(menu)) } else { trackedMenus.remove(ObjectIdentifier(menu)) }
        let open = !trackedMenus.isEmpty
        if menuIsOpen && !open { restartIdleClock(at: now) }
        if menuIsOpen != open { menuIsOpen = open }
    }

    func noteTransport(hovered: Bool, held: Bool, now: Date = Date()) {
        if (holdsTransport && !held) || (pointerOverTransport && !hovered) { restartIdleClock(at: now) }
        if pointerOverTransport != hovered { pointerOverTransport = hovered }
        if holdsTransport != held { holdsTransport = held }
    }

    private func restartIdleClock(at now: Date) {
        lastMoveAt = now
        if pointerInside && !pointerMovedRecently { pointerMovedRecently = true }
    }

    func wakeFromKeyboard(at now: Date) {
        keyboardUntil = now.addingTimeInterval(ControlBarClearance.restSeconds)
        if !keyboardControls { keyboardControls = true }
        hiddenAt = nil
    }

    func noteVoiceOver(_ enabled: Bool) {
        if accessibleControls != enabled { accessibleControls = enabled }
        if enabled { hiddenAt = nil }
    }

    func leaveWindow() {
        trackedMenus.removeAll()
        if menuIsOpen { menuIsOpen = false }
        if pointerOverWindowButtons { pointerOverWindowButtons = false }
        if holdsTransport { holdsTransport = false }
        if pointerOverTransport { pointerOverTransport = false }
        if keyboardControls { keyboardControls = false }
        if accessibleControls { accessibleControls = false }
        keyboardUntil = .distantPast
        // Retain the last real location through a key-window change. Only
        // leaving the picture or actual pointer movement may undo a manual hide.
        if pointerInside { pointerInside = false }
        if pointerMovedRecently { pointerMovedRecently = false }
    }

    /// Ignore trackpad jitter, but never dismiss controls the pointer has
    /// already left the click location to use.
    static func isAtClick(_ point: CGPoint, _ click: CGPoint) -> Bool {
        hypot(point.x - click.x, point.y - click.y) <= 4
    }

    /// Use screen coordinates. A window moving under a stationary mouse
    /// (or a full-screen transition) is not a mouse movement.
    func samplePointer(at point: CGPoint?, isPlaying: Bool, now: Date) {
        let paused = wasPlaying && !isPlaying
        let keyboard = now < keyboardUntil
        if keyboardControls != keyboard { keyboardControls = keyboard }
        wasPlaying = isPlaying
        if let point {
            if let hiddenAt, lastPointer == nil || paused || !Self.isAtClick(point, hiddenAt) {
                self.hiddenAt = nil
            }
            if point != lastPointer || paused { lastMoveAt = now }
        }
        // Leaving the picture must not remount AVKit's floating bar over the
        // video. Even a return to the very same point counts as re-entry.
        lastPointer = point
        let sample = ControlBarPointer.state(inside: point != nil, lastMoveAt: lastMoveAt, now: now)
        if pointerInside != sample.inside { pointerInside = sample.inside }
        if pointerMovedRecently != sample.movedRecently { pointerMovedRecently = sample.movedRecently }
    }

    func toggleControls(at point: CGPoint, isPlaying: Bool, now: Date, wasShown: Bool? = nil) {
        let hide = !accessibleControls && (wasShown ?? controlsShown(isPlaying: isPlaying))
        // A click is a known pointer sample even when focus has just returned
        // or AVKit has replaced its overlay. Clear old re-entry/pause state
        // first: sampling after setting hiddenAt could undo this very click.
        lastMoveAt = now
        samplePointer(at: point, isPlaying: isPlaying, now: now)
        hiddenAt = hide ? point : nil
    }
}

/// Keeping bottom subtitles clear of the playback bar. Pure, for tests.
enum ControlBarClearance {
    /// AVKit's default floating bar is 100 pt tall. Its bottom gap scales
    /// with the free height (measured at six player sizes on macOS 26).
    /// Leave a little space between the glass and the last line of text.
    static func clearance(for playerHeight: Double) -> Double {
        let barHeight = 100.0
        let gap = max(0, playerHeight - barHeight) * 0.2
        return barHeight + gap + 12
    }

    /// AVKit hides its bar after the pointer rests this long during playback.
    static let restSeconds: Double = 3

    static func controlsShown(pointerInside: Bool, movedRecently: Bool, isPlaying: Bool) -> Bool {
        pointerInside && (movedRecently || !isPlaying)
    }

    /// The standard bar keeps its original clearance. When the user moves
    /// it, keep the subtitle on its chosen edge if it fits there, otherwise
    /// move it just past the obstruction, including for top-aligned captions.
    static func lift(
        controlsShown: Bool, alignsTop: Bool, playerHeight: Double, letterbox: Double, verticalMargin: Double,
        bar: CGRect? = nil, cueHeight: Double = 0
    ) -> Double {
        guard controlsShown else { return 0 }
        let inset = max(0, letterbox) + verticalMargin
        let standard = clearance(for: playerHeight)
        guard let bar, abs(bar.maxY + 12 - standard) > 4 else {
            return alignsTop ? 0 : max(0, standard - inset)
        }
        let near = alignsTop ? playerHeight - bar.maxY : bar.minY
        let far = alignsTop ? playerHeight - bar.minY : bar.maxY
        guard near < inset + cueHeight + 12, far + 12 > inset else { return 0 }
        return max(0, min(far + 12 - inset, playerHeight - inset * 2 - cueHeight))
    }

    /// Identify the broad floating panel by its footprint, ignoring the
    /// picture, the narrow scrubber and individual buttons. No private
    /// class names or changes to the system controls. Unknown layouts
    /// retain the measured default clearance.
    @MainActor
    static func floatingPanel(hit: NSView, picture: NSView, player: NSView) -> NSView? {
        guard hit.isDescendant(of: player), !hit.isDescendant(of: picture) else { return nil }
        var candidate: NSView? = hit
        while let view = candidate, view !== player {
            let size = view.bounds.size
            if (80...130).contains(size.height), size.width >= max(200, size.height * 2) { return view }
            candidate = view.superview
        }
        return nil
    }
}

/// The pointer as the subtitle needs it, from samples. Pure, for tests.
enum ControlBarPointer {
    static let sampleSeconds: TimeInterval = 0.2

    struct State: Equatable {
        var inside = false
        var movedRecently = false
    }

    static func state(inside: Bool, lastMoveAt: Date, now: Date) -> State {
        guard inside else { return State() }
        return State(inside: true, movedRecently: now.timeIntervalSince(lastMoveAt) < ControlBarClearance.restSeconds)
    }
}

// MARK: - AppKit host

/// Sits in `AVPlayerView.contentOverlayView`, under the playback controls, and
/// keeps the subtitle on the picture rather than on the letterbox. It never
/// takes clicks, so the controls and the picture behave as before.
final class SubtitleOverlayHost: NSView {
    private let hosting: PassthroughHostingView<SubtitleOverlayView>
    private weak var playerView: AVPlayerView?
    private let videoSize: () -> CGSize?
    /// Followed here, where the pointer is known, and read by the subtitle
    /// and the player window's own controls.
    let chrome: PlayerChrome
    /// Movement comes from the window. The timer covers rest, leaving
    /// the window and playback changes. A tracking area here would keep
    /// AVKit's controls showing indefinitely.
    private var pointerTimer: Timer?
    private weak var floatingPanel: NSView?
    private var transportPressStarted = false
    private var lastAccessibilityProbe = Date.distantPast
    // The second argument keeps the original force-refresh behavior when true.
    var setPictureControlsHidden: ((Bool, Bool) -> Void)?

    init(playerView: AVPlayerView, session: PlaybackSession, appearance: SubtitleOverlayAppearance,
         chrome: PlayerChrome, videoSize: @escaping () -> CGSize?) {
        self.playerView = playerView
        self.chrome = chrome
        self.videoSize = videoSize
        hosting = PassthroughHostingView(rootView: SubtitleOverlayView(session: session, appearance: appearance))
        hosting.sizingOptions = []
        super.init(frame: .zero)
        hosting.rootView = SubtitleOverlayView(session: session, appearance: appearance, chrome: chrome)
        autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pointerTimer?.invalidate()
        pointerTimer = nil
        guard window != nil else { return }
        let timer = Timer(timeInterval: ControlBarPointer.sampleSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.samplePointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
    }

    private func samplePointer() {
        guard let window else { return }
        if !window.isKeyWindow || !window.isVisible || window.attachedSheet != nil {
            transportPressStarted = false
            chrome.leaveWindow()
            return
        }
        if Date().timeIntervalSince(lastAccessibilityProbe) >= 1 {
            lastAccessibilityProbe = Date()
            // Legacy players without a stable transition owner keep their
            // old recovery path. A guarded player recovers in its coordinator.
            let legacy = (playerView as? PlayerVideoView)?.isWindowTransitioning == nil
            syncVoiceOver(NSWorkspace.shared.isVoiceOverEnabled, restoreManualHidden: legacy)
        }
        guard !chrome.menuIsOpen else { return }
        samplePointer(at: window.mouseLocationOutsideOfEventStream, in: window)
        updateBarFrame()
    }

    @discardableResult
    func trackFloatingBar(at point: CGPoint) -> Bool {
        guard let playerView, playerView.controlsStyle == .floating,
              let parent = playerView.superview, let picture = playerView.contentOverlayView,
              let hit = playerView.hitTest(parent.convert(point, from: nil)),
              let panel = ControlBarClearance.floatingPanel(hit: hit, picture: picture, player: playerView),
              !panel.isHiddenOrHasHiddenAncestor, panel.alphaValue > 0.01
        else { return false }
        if floatingPanel !== panel {
            floatingPanel = panel
            updateBarFrame()
        }
        return true
    }

    func beginTransportPress(at point: CGPoint) {
        transportPressStarted = trackFloatingBar(at: point)
    }

    func endTransportPress() {
        transportPressStarted = false
    }

    func wakeForKeyboardNavigation() {
        let wasHidden = chrome.pictureControlsHidden
        chrome.wakeFromKeyboard(at: Date())
        if wasHidden { setPictureControlsHidden?(false, true) }
    }

    private func updateBarFrame() {
        var rect: CGRect?
        if let panel = floatingPanel, let playerView, panel.isDescendant(of: playerView) {
            let position = convert(panel.bounds, from: panel)
            if bounds.insetBy(dx: -1, dy: -1).contains(position) { rect = position }
        } else {
            floatingPanel = nil
        }
        if chrome.floatingBarFrame != rect { chrome.floatingBarFrame = rect }
    }

    /// Observe only boundary changes. Motion within the picture updates
    /// the unobserved timestamp without repainting the player each frame.
    func samplePointer(at point: CGPoint, in window: NSWindow) {
        let windowActive = window.isKeyWindow && window.isVisible && window.attachedSheet == nil
        let overButtons = windowActive && PlayerWindowButtons.contains(point, in: window)
        let inside = overButtons || (windowActive && bounds.contains(convert(point, from: nil)))
        let isPlaying = rootView.session.isPlaying
        let wasShown = chrome.controlsShown(isPlaying: isPlaying)
        let wasHidden = chrome.pictureControlsHidden
        // AppKit can consume mouse-up inside its slider tracking loop.
        // The timer also sees physical release, so protection cannot stick.
        let pressed = windowActive && (NSEvent.pressedMouseButtons & 1) != 0
        if !pressed { transportPressStarted = false }
        chrome.noteTransport(hovered: inside && !overButtons && trackFloatingBar(at: point),
                             held: transportPressStarted && pressed)
        let enteredButton = overButtons && !chrome.pointerOverWindowButtons
        if chrome.pointerOverWindowButtons != overButtons { chrome.pointerOverWindowButtons = overButtons }
        chrome.samplePointer(at: inside ? window.convertPoint(toScreen: point) : nil, isPlaying: isPlaying, now: Date())
        if enteredButton || (!wasShown && chrome.controlsShown(isPlaying: isPlaying)) {
            // SwiftUI's onChange runs after the event. The first click may
            // already be queued when the pointer enters the title bar.
            PlayerWindowButtons.reveal(in: window)
        }
        if wasHidden != chrome.pictureControlsHidden {
            setPictureControlsHidden?(chrome.pictureControlsHidden, true)
        }
    }

    func syncVoiceOver(_ enabled: Bool, restoreManualHidden: Bool) {
        let wasHidden = chrome.pictureControlsHidden
        if enabled && wasHidden {
            guard restoreManualHidden, let view = playerView as? PlayerVideoView,
                  view.player != nil, let window = view.window, window.isKeyWindow, window.isVisible,
                  !window.isMiniaturized, window.attachedSheet == nil, NSApplication.shared.isActive,
                  !view.isHiddenOrHasHiddenAncestor else { return }
            if view.controlsStyle != .floating {
                guard NSEvent.pressedMouseButtons == 0, !chrome.holdsTransport, !chrome.menuIsOpen,
                      !view.hasNativeControlFocus(in: window) else { return }
            }
        }
        chrome.noteVoiceOver(enabled)
        if wasHidden && !chrome.pictureControlsHidden { setPictureControlsHidden?(false, false) }
    }

    func toggleControls(at screenPoint: CGPoint, wasShown: Bool?) {
        // A resign-key event clears the cached accessibility flag. Read the
        // actual preference before a picture click can hide native controls.
        let voiceOver = NSWorkspace.shared.isVoiceOverEnabled
        syncVoiceOver(voiceOver, restoreManualHidden: false)
        guard !voiceOver else { return }
        chrome.toggleControls(at: screenPoint, isPlaying: rootView.session.isPlaying, now: Date(), wasShown: wasShown)
        setPictureControlsHidden?(chrome.pictureControlsHidden, true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var rootView: SubtitleOverlayView {
        get { hosting.rootView }
        set { hosting.rootView = newValue }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let videoBounds = playerView.map { convert($0.videoBounds, from: $0) }
        hosting.frame = SubtitleOverlayFrame.videoRect(videoBounds: videoBounds, videoSize: videoSize(), in: bounds)
        let letterbox = Double(hosting.frame.minY - bounds.minY)
        if chrome.bottomLetterbox != letterbox { chrome.bottomLetterbox = letterbox }
        if chrome.playerHeight != bounds.height { chrome.playerHeight = bounds.height }
        updateBarFrame()
    }
}

final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
