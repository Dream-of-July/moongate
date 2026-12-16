import AVFoundation
import MoongateRemoteCore
import os
import SwiftUI
import UIKit

/// The player. Upright it reads like Now Playing in Music: the picture on
/// top with 收起 and "…" in its corners, then the title, the transcript in
/// the middle like lyrics (or what to watch next), and at the bottom the
/// timeline, the transport and one row with 字幕 and the transcript switch.
/// Turned sideways the picture fills the screen and a tap brings the
/// controls over it. One tree for both, so the picture keeps playing through
/// a rotation. Always dark.
struct PlayerScreen: View {
    let controller: PlayerController
    /// Starts the videos offered under 接着看; it lives here so it outlasts
    /// the video it replaces.
    @State private var launcher = PlaybackLauncher()

    var body: some View {
        PlayerPage(controller: controller, launcher: launcher)
            // A new video starts with fresh controls and a fresh picture layer.
            .id(ObjectIdentifier(controller))
            .preferredColorScheme(.dark)
            .onAppear { OrientationLock.set(.allButUpsideDown) }
    }
}

/// What a control tells the page: it was used, so the controls stay a while
/// longer, or a menu opened or closed, so they stay while it is open.
struct ControlsActivity {
    var interacted: () -> Void = {}
    var menu: (_ isOpen: Bool) -> Void = { _ in }
}

private struct PlayerPage: View {
    @Bindable var controller: PlayerController
    let launcher: PlaybackLauncher
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    /// A menu is open: the controls under it stay.
    @State private var isMenuOpen = false
    @State private var fills = false
    @State private var skipFlash: SkipFlash?
    @State private var dragDown: CGFloat = 0
    @State private var stageWidth: CGFloat = 0
    /// Top of the sideways timeline, in screen points: subtitles stay above
    /// it while the controls show.
    @State private var controlsTop: CGFloat?
    /// The full-screen item locked the screen sideways (true) or upright
    /// (false). Rotation goes back to the phone once the screen has turned
    /// and the phone is held the same way, so it never flips straight back.
    @State private var lockedLandscape: Bool?
    /// The first tap of a possible double tap and whether the controls
    /// showed before it, so a double tap leaves them as they were.
    @State private var lastTap: (date: Date, controlsWereVisible: Bool)?

    /// Without a touch for this long while playing, the controls go.
    private static let hideDelay: Duration = .seconds(3)

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            VStack(spacing: 0) {
                stage(landscape: landscape, safeArea: geo.safeAreaInsets)
                    .frame(height: landscape ? nil : min(geo.size.width * 9 / 16, geo.size.height * 0.4))
                    .frame(maxHeight: landscape ? .infinity : nil)
                if !landscape {
                    PortraitPanel(controller: controller, launcher: launcher, activity: activity)
                }
            }
            .background { Backdrop(item: controller.item, landscape: landscape) }
            .offset(y: dragDown)
            .statusBarHidden(landscape)
            .persistentSystemOverlays(landscape && !controlsVisible ? .hidden : .automatic)
            .onChange(of: landscape) {
                releaseLockIfSettled(landscape: landscape)
                // Turning the screen closes any open menu.
                isMenuOpen = false
                showControls()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                releaseLockIfSettled(landscape: landscape)
            }
        }
        .onAppear { showControls() }
        .onDisappear { hideTask?.cancel() }
        .onChange(of: controller.intendsToPlay) { _, playing in
            if playing { scheduleHide() } else { showControls(autoHide: false) }
        }
        // A pick from a menu keeps the controls up a little longer.
        .onChange(of: controller.subtitleMode) { extendControls() }
        .onChange(of: controller.subtitleSize) { extendControls() }
        .onChange(of: controller.rate) { extendControls() }
        .onChange(of: controller.showsTranscript) { extendControls() }
        .onChange(of: voiceOver) { showControls() }
    }

    private var activity: ControlsActivity {
        ControlsActivity(interacted: { extendControls() }, menu: { menuChanged(isOpen: $0) })
    }

    // MARK: Picture

    private func stage(landscape: Bool, safeArea: EdgeInsets) -> some View {
        let fill = fills && landscape
        // Sideways the picture runs under the rounded corners and the island;
        // the controls and the subtitles stay clear of them.
        let insets = landscape ? safeArea : EdgeInsets()
        let visible = controlsVisible || controller.failure != nil
        // Upright with the transcript on, the line is read there: the
        // picture does not show it a second time.
        let drawsLines = landscape || !controller.isTranscriptShown
        return ZStack {
            GeometryReader { geo in
                let bounds = CGRect(origin: .zero, size: geo.size)
                let picture = PictureGeometry.rect(picture: controller.presentationSize, fallback: controller.file.video, in: geo.size, fills: fill)
                let shown = picture.intersection(bounds)
                ZStack {
                    Color.black
                    VideoSurface(controller: controller, fills: fill)
                    if controller.isPreparing {
                        PosterFrame(item: controller.item, rect: shown)
                    }
                    SubtitleLayer(
                        // Out of sync while loading, hidden by the dimmed failure, absent in the small window.
                        lines: !drawsLines || controller.isPreparing || controller.failure != nil || controller.isPictureInPictureActive ? [] : controller.currentLines,
                        area: shown,
                        bottom: subtitleBottom(visible: shown, bounds: bounds, insets: insets, originY: geo.frame(in: .global).minY, landscape: landscape),
                        maxWidth: min(shown.width * 0.92, bounds.width - insets.leading - insets.trailing - 16),
                        scale: controller.subtitleSize.scale
                    )
                }
                .animation(.easeOut(duration: 0.3), value: controller.isPreparing)
                .accessibilityHidden(true)
            }
            .ignoresSafeArea(edges: landscape ? .all : [])

            if controller.failure != nil {
                Color.black.opacity(0.55).ignoresSafeArea(edges: landscape ? .all : [])
            } else if controller.isPictureInPictureActive {
                Label("正在画中画播放", systemImage: "pip")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if controller.isLoading, !(landscape && visible) {
                // Sideways with the controls up, the play button turns into the spinner instead.
                Spinner()
            }
            if let flash = skipFlash {
                SkipFlashView(flash: flash)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: flash.forward ? .trailing : .leading)
                    .padding(.horizontal, stageWidth * 0.12)
                    .allowsHitTesting(false)
            }
            // Taps, pinches and the swipe land on the picture only: every
            // button above this layer gets its touch first, with no wait
            // for a double tap to fail.
            Color.clear
                .contentShape(.rect)
                .ignoresSafeArea(edges: landscape ? .all : [])
                .onTapGesture { tapped() }
                .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { skipFromDoubleTap(at: $0.location) })
                .simultaneousGesture(
                    MagnifyGesture().onEnded { value in
                        withAnimation(.easeInOut(duration: 0.2)) { fills = value.magnification > 1 }
                    },
                    including: landscape ? .all : .none
                )
                .simultaneousGesture(swipeDownToClose, including: landscape ? .none : .all)
                .accessibilityHidden(true)
            if landscape {
                LandscapeControls(
                    controller: controller,
                    visible: visible,
                    activity: activity,
                    close: close,
                    fullScreen: FullScreenItem(isOn: true) { rotate(to: .portrait) },
                    reportTop: { controlsTop = $0 }
                )
            } else {
                // Upright the controls under the picture never hide, so 收起
                // and "…" stay too, as in Music: a hidden 收起 took the first
                // tap only to show itself.
                PortraitCorners(
                    controller: controller,
                    visible: true,
                    activity: activity,
                    close: close,
                    fullScreen: FullScreenItem(isOn: false) {
                        // Held sideways with rotation locked: turn the way the phone already faces.
                        rotate(to: UIDevice.current.orientation == .landscapeRight ? .landscapeLeft : .landscapeRight)
                    }
                )
            }
            if controller.failure != nil {
                FailureMessage(text: model.isOnline ? "视频没有加载出来" : "连不上 Mac，视频没有加载出来", retry: controller.retry)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stageWidth = $0 }
    }

    /// The lowest the last subtitle line may sit: the Mac's 5 % margin, at
    /// least 16 pt above the home indicator, and sideways above the
    /// timeline while the controls show (upright no control sits on the
    /// bottom of the picture).
    private func subtitleBottom(visible: CGRect, bounds: CGRect, insets: EdgeInsets, originY: CGFloat, landscape: Bool) -> CGFloat {
        var bottom = min(visible.maxY - visible.height * 0.05, bounds.maxY - insets.bottom - 16)
        if landscape, controlsVisible, let top = controlsTop { bottom = min(bottom, top - originY - 12) }
        return max(bottom, visible.minY)
    }

    // MARK: Gestures

    /// One tap shows or hides the controls at once. The second tap of a
    /// double tap puts them back as they were before the first, so
    /// skipping never flips them.
    private func tapped() {
        // A tap reaching the picture means no menu is open (closing one
        // takes the tap), whatever the last word from the menus was.
        isMenuOpen = false
        let now = Date()
        if let last = lastTap, now.timeIntervalSince(last.date) < 0.35 {
            lastTap = nil
            if last.controlsWereVisible { showControls() } else { hideControls() }
            return
        }
        lastTap = (now, controlsVisible)
        toggleControls()
    }

    private func skipFromDoubleTap(at location: CGPoint) {
        let forward = location.x > stageWidth / 2
        controller.skip(by: forward ? 10 : -10)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let flash = SkipFlash(forward: forward)
        withAnimation(.easeOut(duration: 0.15)) { skipFlash = flash }
        Task {
            try? await Task.sleep(for: .milliseconds(650))
            if skipFlash == flash { withAnimation(.easeIn(duration: 0.25)) { skipFlash = nil } }
        }
    }

    private var swipeDownToClose: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in dragDown = max(0, value.translation.height) }
            .onEnded { value in
                if value.translation.height > 140 || value.predictedEndTranslation.height > 320 {
                    close()
                } else {
                    withAnimation(.spring(duration: 0.3)) { dragDown = 0 }
                }
            }
    }

    // MARK: Controls visibility

    private func toggleControls() {
        if controlsVisible && controller.intendsToPlay && !voiceOver {
            hideControls()
        } else {
            showControls()
        }
    }

    private func hideControls() {
        hideTask?.cancel()
        guard !voiceOver else { return }
        withAnimation(fade) { controlsVisible = false }
    }

    private func showControls(autoHide: Bool = true) {
        if !controlsVisible { withAnimation(fade) { controlsVisible = true } }
        if autoHide { scheduleHide() } else { hideTask?.cancel() }
    }

    /// A control was used: the controls stay a while longer if they show.
    /// Upright the row under the picture is always there, and using it does
    /// not bring back the buttons on the picture.
    private func extendControls() {
        if controlsVisible { scheduleHide() }
    }

    /// Hides the controls once nothing has touched them for a while: not
    /// while paused, scrubbing, a menu is open, something failed, or
    /// VoiceOver is on (it needs them where it found them).
    private func scheduleHide() {
        hideTask?.cancel()
        guard !voiceOver, !isMenuOpen else { return }
        hideTask = Task {
            try? await Task.sleep(for: Self.hideDelay)
            guard !Task.isCancelled, controller.intendsToPlay, controller.scrubTime == nil,
                  controller.failure == nil, !isMenuOpen else { return }
            withAnimation(fade) { controlsVisible = false }
        }
    }

    private func menuChanged(isOpen: Bool) {
        isMenuOpen = isOpen
        if isOpen { hideTask?.cancel() } else { extendControls() }
    }

    private var fade: Animation { .easeOut(duration: reduceMotion ? 0.15 : 0.2) }

    // MARK: Actions

    private func close() {
        hideTask?.cancel()
        PlayerPresenter.shared.close()
    }

    /// Locks the screen to `mask` first, so the request is allowed even
    /// with the phone held the other way or rotation locked, then asks for
    /// the turn. When the system refuses, rotation goes back to the phone.
    private func rotate(to mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        lockedLandscape = mask.contains(.landscapeLeft) || mask.contains(.landscapeRight)
        OrientationLock.set(mask)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            Logger.player.error("Turning the player failed: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in PlayerPage.releaseLock() }
        }
    }

    /// Hands rotation back once the screen faces the way it was asked to
    /// and the phone agrees (or lies flat): turning the phone then works
    /// both ways again.
    private func releaseLockIfSettled(landscape: Bool) {
        guard let locked = lockedLandscape, locked == landscape else { return }
        let device = UIDevice.current.orientation
        let agrees = device.isLandscape ? landscape : (device.isPortrait ? !landscape : true)
        guard agrees else { return }
        lockedLandscape = nil
        Self.releaseLock()
    }

    private static func releaseLock() {
        // Closing the player turns it upright and locks portrait; leave that alone.
        guard PlayerPresenter.shared.controller != nil else { return }
        OrientationLock.set(.allButUpsideDown)
    }
}

extension Logger {
    static let player = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Moongate", category: "player")
}

// MARK: - Around the picture

/// A blurred, darkened copy of the cover behind the upright player, as
/// Music does behind Now Playing; plain black sideways.
private struct Backdrop: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem
    let landscape: Bool

    var body: some View {
        Color.black
            .overlay {
                // An overlay, so the filled image never sizes the page.
                if !landscape, let image = model.covers.cached(item, width: 640) ?? model.covers.cached(item, width: 1280) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: 60, opaque: true)
                        .saturation(1.3)
                        .opacity(0.5)
                    LinearGradient(colors: [.black.opacity(0.25), .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                }
            }
            .clipped()
            .ignoresSafeArea()
    }
}

/// The cover in the picture's place until the first frame, instead of a
/// black box. Only a cover already on the phone; no placeholder.
private struct PosterFrame: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem
    let rect: CGRect

    var body: some View {
        if let image = model.covers.cached(item, width: 1280) ?? model.covers.cached(item, width: 640) {
            Color.clear
                .aspectRatio(Theme.cardAspect, contentMode: .fit)
                .overlay {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
                .clipped()
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
                .transition(.opacity)
        }
    }
}

/// One plain sentence and one way out, over a dimmed picture.
private struct FailureMessage: View {
    let text: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Text(text)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
            Button("重试", action: retry)
                .buttonStyle(.glass)
        }
        .padding(24)
    }
}

private struct Spinner: View {
    var body: some View {
        ProgressView()
            .controlSize(.large)
            .tint(.white)
            .accessibilityLabel("正在加载")
    }
}

private struct SkipFlash: Equatable {
    let forward: Bool
    let id = UUID()
}

private struct SkipFlashView: View {
    let flash: SkipFlash

    var body: some View {
        Image(systemName: flash.forward ? "goforward.10" : "gobackward.10")
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 72, height: 72)
            .glassEffect(.clear, in: .circle)
            .transition(.scale(scale: 0.8).combined(with: .opacity))
            .accessibilityHidden(true)
    }
}

// MARK: - Picture and subtitles

/// Where the picture lands inside its area. Filled, it runs past the edges;
/// the caller keeps the part that shows.
private enum PictureGeometry {
    static func rect(picture: CGSize, fallback: VideoTrackInfo?, in area: CGSize, fills: Bool) -> CGRect {
        var size = picture
        if size.width <= 0 || size.height <= 0, let v = fallback, v.width > 0, v.height > 0 {
            size = CGSize(width: v.width, height: v.height)
        }
        guard size.width > 0, size.height > 0, area.width > 0, area.height > 0 else { return CGRect(origin: .zero, size: area) }
        let fit = min(area.width / size.width, area.height / size.height)
        let scale = fills ? max(area.width / size.width, area.height / size.height) : fit
        let shown = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (area.width - shown.width) / 2, y: (area.height - shown.height) / 2, width: shown.width, height: shown.height)
    }
}

/// An AVPlayerLayer in a view, handed to the controller for Picture in Picture.
private struct VideoSurface: UIViewRepresentable {
    let controller: PlayerController
    let fills: Bool

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = .black
        // Only a picture: touches go to the controls and gestures above it.
        view.isUserInteractionEnabled = false
        view.playerLayer.player = controller.player
        controller.attach(view.playerLayer)
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== controller.player { view.playerLayer.player = controller.player }
        view.playerLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
    }

    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// The current lines over the visible picture, sized from its height like
/// the Mac draws them but never below what a phone can read, their last
/// line resting on `bottom`. The translation sits above the original, as
/// on the Mac.
private struct SubtitleLayer: View {
    let lines: [ShownLine]
    let area: CGRect
    let bottom: CGFloat
    let maxWidth: CGFloat
    let scale: Double
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let height = Double(area.height)
        let span = max(0, bottom - area.minY)
        // Increase Contrast thickens the outline and drops the fade, as on the Mac.
        let increased = contrast == .increased
        VStack(spacing: 4 * scale) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let size = Self.fontSize(line.role, pictureHeight: height) * scale
                OutlinedText(
                    text: line.text,
                    language: line.language,
                    size: size,
                    // The Mac's outline is 1/13 of the main size.
                    outline: max(1, size / 13) * (increased ? 1.6 : 1),
                    opacity: increased ? 1 : (line.role == .main ? 0.96 : 0.8)
                )
            }
        }
        .frame(maxWidth: max(0, maxWidth))
        .frame(width: area.width, height: span, alignment: .bottom)
        .position(x: area.midX, y: area.minY + span / 2)
        .animation(.easeOut(duration: 0.2), value: bottom)
        .allowsHitTesting(false)
    }

    /// 16 pt for the main line and 13 pt for the second at the least: an
    /// upright 16:9 picture is only ~220 pt tall.
    static func fontSize(_ role: SubtitleLine.Role, pictureHeight: Double) -> Double {
        max(SubtitleLine.fontSize(role: role, pictureHeight: pictureHeight), role == .main ? 16 : 13)
    }
}

/// Copies of the glyphs around a circle make the outline, faded as one layer
/// so overlaps do not darken.
private struct OutlinedText: View {
    let text: String
    let language: Locale.Language?
    let size: Double
    let outline: Double
    let opacity: Double

    var body: some View {
        let label = Text(text)
            .typesettingLanguage(language ?? Locale.Language(identifier: "und"), isEnabled: language != nil)
            .font(.system(size: size, weight: .medium))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        ZStack {
            ZStack {
                ForEach(0..<8, id: \.self) { i in
                    let angle = Double(i) / 8 * 2 * .pi
                    label.foregroundStyle(.black).offset(x: cos(angle) * outline, y: sin(angle) * outline)
                }
            }
            .compositingGroup()
            label.foregroundStyle(.white)
        }
        .opacity(opacity)
    }
}
