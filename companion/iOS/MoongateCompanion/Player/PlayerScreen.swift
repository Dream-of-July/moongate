import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit

/// The player. Upright, the picture sits on top with the controls, the
/// subtitle switch and the subtitles rolling like lyrics under it; turned
/// sideways, the picture fills the screen and the controls float over it.
/// One tree for both, so the picture keeps playing through a rotation.
struct PlayerScreen: View {
    @Bindable var controller: PlayerController
    @Environment(AppModel.self) private var model
    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var fills = false
    @State private var skipFlash: SkipFlash?
    @State private var dragDown: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            VStack(spacing: 0) {
                if !landscape {
                    PortraitTopBar(controller: controller, close: close)
                }
                videoArea(landscape: landscape)
                    .frame(height: landscape ? nil : min(geo.size.width * 9 / 16, geo.size.height * 0.4))
                    .frame(maxHeight: landscape ? .infinity : nil)
                    .ignoresSafeArea(edges: landscape ? .all : [])
                if !landscape {
                    PortraitPanel(controller: controller, enterFullScreen: { rotate(to: .landscapeRight) })
                }
            }
            .background { background(landscape: landscape) }
            .offset(y: dragDown)
            .statusBarHidden(landscape)
            .persistentSystemOverlays(landscape && !controlsVisible ? .hidden : .automatic)
            .onChange(of: landscape) { _, _ in showControls() }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            OrientationLock.set(.allButUpsideDown)
            showControls()
        }
        .onChange(of: controller.isPlaying) { _, playing in
            if playing { scheduleHide() } else { showControls(autoHide: false) }
        }
    }

    // MARK: Picture

    private func videoArea(landscape: Bool) -> some View {
        GeometryReader { geo in
            let rect = PictureGeometry.rect(picture: controller.presentationSize, fallback: controller.file.video, in: geo.size, fills: fills && landscape)
            ZStack {
                Color.black
                VideoSurface(controller: controller, fills: fills && landscape)
                SubtitleLayer(
                    lines: controller.currentLines,
                    pictureRect: rect,
                    scale: controller.subtitleSize.scale,
                    lift: landscape && controlsVisible ? 64 : 0
                )
                if controller.isBuffering && !controller.isPictureInPictureActive {
                    ProgressView().controlSize(.large).tint(.white)
                }
                if controller.isPictureInPictureActive {
                    Label("正在画中画播放", systemImage: "pip")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let flash = skipFlash {
                    SkipFlashView(flash: flash)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: flash.forward ? .trailing : .leading)
                        .padding(.horizontal, geo.size.width * 0.12)
                        .allowsHitTesting(false)
                }
                if landscape {
                    LandscapeControls(controller: controller, visible: controlsVisible, close: close, exitFullScreen: { rotate(to: .portrait) }, interacted: { showControls() })
                } else {
                    Button { rotate(to: .landscapeRight) } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.footnote.weight(.semibold))
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(10)
                    .opacity(controlsVisible ? 1 : 0)
                    .accessibilityLabel("全屏")
                }
                if let failure = controller.failure {
                    FailureCard(text: failure, close: close)
                }
            }
            .contentShape(.rect)
            .gesture(doubleTapToSkip(width: geo.size.width))
            .simultaneousGesture(TapGesture().onEnded { toggleControls() })
            .simultaneousGesture(MagnifyGesture().onEnded { value in
                guard landscape else { return }
                withAnimation(.easeInOut(duration: 0.2)) { fills = value.magnification > 1 }
            })
            .simultaneousGesture(landscape ? nil : swipeDownToClose)
        }
    }

    @ViewBuilder private func background(landscape: Bool) -> some View {
        if landscape {
            Color.black.ignoresSafeArea()
        } else {
            ArtworkBackdrop(item: controller.item)
        }
    }

    // MARK: Gestures

    private func doubleTapToSkip(width: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2).onEnded { value in
            let forward = value.location.x > width / 2
            controller.skip(by: forward ? 10 : -10)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            let flash = SkipFlash(forward: forward)
            withAnimation(.easeOut(duration: 0.15)) { skipFlash = flash }
            Task {
                try? await Task.sleep(for: .milliseconds(650))
                if skipFlash == flash { withAnimation(.easeIn(duration: 0.25)) { skipFlash = nil } }
            }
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
        if controlsVisible && controller.isPlaying {
            withAnimation(.easeOut(duration: 0.2)) { controlsVisible = false }
        } else {
            showControls()
        }
    }

    private func showControls(autoHide: Bool = true) {
        withAnimation(.easeOut(duration: 0.2)) { controlsVisible = true }
        if autoHide { scheduleHide() } else { hideTask?.cancel() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, controller.isPlaying, controller.scrubTime == nil else { return }
            withAnimation(.easeIn(duration: 0.3)) { controlsVisible = false }
        }
    }

    // MARK: Actions

    private func close() {
        hideTask?.cancel()
        PlayerPresenter.shared.close()
        // Browse screens are portrait only: turn back on the way out.
        OrientationLock.set(.portrait)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
           scene.effectiveGeometry.interfaceOrientation.isLandscape {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        }
    }

    private func rotate(to mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        // Hand rotation back to the device right after, so turning the
        // phone still works.
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard PlayerPresenter.shared.controller != nil else { return }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: OrientationLock.mask)) { _ in }
        }
    }
}

// MARK: - Portrait parts

private struct PortraitTopBar: View {
    let controller: PlayerController
    let close: () -> Void

    var body: some View {
        HStack {
            Button(action: close) {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("关闭")
            Spacer()
            if controller.isPictureInPicturePossible {
                Button { controller.togglePictureInPicture() } label: {
                    Image(systemName: controller.isPictureInPictureActive ? "pip.exit" : "pip.enter")
                        .font(.body.weight(.medium))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("画中画")
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }
}

private struct PortraitPanel: View {
    @Bindable var controller: PlayerController
    let enterFullScreen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(controller.item.title)
                    .font(.title3.bold())
                    .lineLimit(2)
                if let site = controller.item.site {
                    Text(site).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 18)

            Scrubber(controller: controller)

            HStack(spacing: 0) {
                Spacer()
                TransportButton(symbol: "gobackward.10", size: 26, label: "后退 10 秒") { controller.skip(by: -10) }
                Spacer()
                TransportButton(symbol: controller.isPlaying ? "pause.fill" : "play.fill", size: 40, label: controller.isPlaying ? "暂停" : "播放") { controller.togglePlay() }
                Spacer()
                TransportButton(symbol: "goforward.10", size: 26, label: "前进 10 秒") { controller.skip(by: 10) }
                Spacer()
            }

            SubtitleBar(controller: controller)

            if controller.subtitleMode != .off, let subs = controller.subtitles, !subs.cues.isEmpty {
                RollingSubtitles(controller: controller, subtitles: subs)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 22)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// The switch people reach for most sits right under the picture; size and
/// speed are one tap further.
private struct SubtitleBar: View {
    @Bindable var controller: PlayerController

    var body: some View {
        HStack(spacing: 10) {
            if controller.availableModes.count > 1 {
                Picker("字幕", selection: $controller.subtitleMode) {
                    ForEach(controller.availableModes, id: \.self) { mode in
                        Text(SubtitlePreferences.label(mode)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            } else {
                Text(controller.subtitles == nil ? "这个视频没有字幕" : "原文字幕")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Menu {
                PlaybackOptions(controller: controller, includeModes: false)
            } label: {
                // The symbol localises to "大小" in Chinese; the Latin "Aa" reads better.
                Image(systemName: "textformat.size")
                    .environment(\.locale, Locale(identifier: "en"))
                    .font(.body.weight(.medium))
                    .frame(width: 36, height: 32)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("字号和速度")
        }
    }
}

/// The subtitles as Apple Music shows lyrics: the line being spoken is
/// bright, the rest dim; it follows the video unless the person is reading
/// back, and tapping a line jumps there.
private struct RollingSubtitles: View {
    let controller: PlayerController
    let subtitles: RemoteSubtitles
    @State private var browsingUntil = Date.distantPast

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(subtitles.cues.indices, id: \.self) { index in
                        let cue = subtitles.cues[index]
                        let current = index == controller.cueIndex
                        Button { controller.seek(to: cue.start + 0.01) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(controller.subtitleMode.lines(for: cue).enumerated()), id: \.offset) { _, line in
                                    Text(line.text)
                                        .font(line.role == .main ? .title3.weight(.bold) : .callout.weight(.medium))
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .foregroundStyle(.white)
                            .opacity(current ? 1 : 0.32)
                            .scaleEffect(current ? 1 : 0.97, anchor: .leading)
                            .animation(.easeOut(duration: 0.25), value: current)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .padding(.vertical, 24)
            }
            .scrollIndicators(.hidden)
            .mask {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08), .init(color: .black, location: 0.85), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting || phase == .decelerating { browsingUntil = Date().addingTimeInterval(3) }
            }
            .onChange(of: controller.cueIndex) { _, index in
                guard let index, Date() > browsingUntil else { return }
                withAnimation(.smooth(duration: 0.45)) { proxy.scrollTo(index, anchor: UnitPoint(x: 0.5, y: 0.25)) }
            }
            .onAppear {
                if let index = controller.cueIndex { proxy.scrollTo(index, anchor: UnitPoint(x: 0.5, y: 0.25)) }
            }
        }
    }
}

// MARK: - Landscape controls

private struct LandscapeControls: View {
    @Bindable var controller: PlayerController
    let visible: Bool
    let close: () -> Void
    let exitFullScreen: () -> Void
    let interacted: () -> Void

    var body: some View {
        ZStack {
            LinearGradient(stops: [.init(color: .black.opacity(0.55), location: 0), .init(color: .clear, location: 0.25), .init(color: .clear, location: 0.7), .init(color: .black.opacity(0.6), location: 1)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            VStack {
                HStack(spacing: 14) {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 36, height: 36)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("关闭")
                    Text(controller.item.title)
                        .font(.headline)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if controller.isPictureInPicturePossible {
                        Button { controller.togglePictureInPicture() } label: {
                            Image(systemName: "pip.enter").font(.body.weight(.medium)).frame(width: 36, height: 36)
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .accessibilityLabel("画中画")
                    }
                }
                Spacer()
                HStack(spacing: 44) {
                    TransportButton(symbol: "gobackward.10", size: 34, label: "后退 10 秒") { controller.skip(by: -10); interacted() }
                    TransportButton(symbol: controller.isPlaying ? "pause.fill" : "play.fill", size: 52, label: controller.isPlaying ? "暂停" : "播放") { controller.togglePlay(); interacted() }
                    TransportButton(symbol: "goforward.10", size: 34, label: "前进 10 秒") { controller.skip(by: 10); interacted() }
                }
                Spacer()
                HStack(alignment: .center, spacing: 14) {
                    Scrubber(controller: controller, onChange: interacted)
                    Menu {
                        PlaybackOptions(controller: controller, includeModes: true)
                    } label: {
                        Image(systemName: "captions.bubble").font(.body.weight(.medium)).frame(width: 36, height: 36)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("字幕")
                    Button(action: exitFullScreen) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left").font(.body.weight(.medium)).frame(width: 36, height: 36)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("退出全屏")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
    }
}

// MARK: - Shared parts

/// Subtitle mode, size and speed, as menu sections with check marks.
struct PlaybackOptions: View {
    @Bindable var controller: PlayerController
    let includeModes: Bool

    var body: some View {
        if includeModes, controller.availableModes.count > 1 {
            Picker(selection: $controller.subtitleMode) {
                ForEach(controller.availableModes, id: \.self) { Text(SubtitlePreferences.label($0)).tag($0) }
            } label: { Text("字幕") }
            .pickerStyle(.inline)
        }
        Picker(selection: $controller.subtitleSize) {
            ForEach(SubtitleSize.allCases) { Text($0.label).tag($0) }
        } label: { Text("字号") }
        .pickerStyle(.inline)
        Picker(selection: $controller.rate) {
            ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { rate in
                Text(rate == 1 ? "正常速度" : "\(rate.formatted(.number.precision(.fractionLength(0...2)))) 倍").tag(rate)
            }
        } label: { Text("播放速度") }
        .pickerStyle(.inline)
    }
}

struct TransportButton: View {
    let symbol: String
    let size: CGFloat
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: size * 1.7, height: size * 1.7)
                .contentShape(.circle)
        }
        .buttonStyle(TransportPressStyle())
        .foregroundStyle(.white)
        .accessibilityLabel(label)
    }
}

private struct TransportPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                Circle().fill(.white.opacity(configuration.isPressed ? 0.14 : 0))
            }
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

/// A thin line that thickens under the finger, with elapsed and remaining
/// time under it, like the TV app's.
struct Scrubber: View {
    let controller: PlayerController
    var onChange: () -> Void = {}
    @State private var dragging = false

    var body: some View {
        let duration = max(controller.duration, 0.1)
        let shown = controller.scrubTime ?? controller.currentTime
        VStack(spacing: 4) {
            GeometryReader { geo in
                let fraction = min(max(shown / duration, 0), 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22))
                    Capsule().fill(.white).frame(width: max(dragging ? 10 : 6, geo.size.width * fraction))
                }
                .frame(height: dragging ? 10 : 5)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !dragging {
                                dragging = true
                                UISelectionFeedbackGenerator().selectionChanged()
                            }
                            controller.scrubTime = min(max(value.location.x / geo.size.width, 0), 1) * duration
                            onChange()
                        }
                        .onEnded { _ in
                            if let time = controller.scrubTime { controller.seek(to: time) }
                            controller.scrubTime = nil
                            dragging = false
                            onChange()
                        }
                )
            }
            .frame(height: 22)
            HStack {
                Text(Format.clock(shown))
                Spacer()
                Text("-" + Format.clock(max(duration - shown, 0)))
            }
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(dragging ? 0.95 : 0.6))
        }
        .animation(.spring(duration: 0.25), value: dragging)
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(Format.clock(shown))，共 \(Format.clock(duration))")
        .accessibilityAdjustableAction { direction in
            controller.skip(by: direction == .increment ? 10 : -10)
        }
    }
}

/// A blurred, darkened copy of the cover behind the upright player, as
/// Apple Music does behind Now Playing.
private struct ArtworkBackdrop: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem

    var body: some View {
        ZStack {
            Color.black
            if let image = model.covers.cached(item, width: 640) ?? model.covers.cached(item, width: 1280) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 60, opaque: true)
                    .saturation(1.3)
                    .opacity(0.55)
            }
            LinearGradient(colors: [.black.opacity(0.2), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }
}

private struct FailureCard: View {
    let text: String
    let close: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.title2)
            Text(text).font(.callout).multilineTextAlignment(.center)
            Button("关闭", action: close).buttonStyle(.glass)
        }
        .padding(24)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }
}

struct SkipFlash: Equatable {
    let forward: Bool
    let id = UUID()
}

private struct SkipFlashView: View {
    let flash: SkipFlash

    var body: some View {
        Label(flash.forward ? "10 秒" : "10 秒", systemImage: flash.forward ? "goforward.10" : "gobackward.10")
            .labelStyle(.iconOnly)
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 72, height: 72)
            .glassEffect(.regular, in: .circle)
            .transition(.scale(scale: 0.8).combined(with: .opacity))
    }
}

// MARK: - Picture and subtitles

/// Where the picture lands inside its area.
enum PictureGeometry {
    static func rect(picture: CGSize, fallback: VideoTrackInfo?, in area: CGSize, fills: Bool) -> CGRect {
        var size = picture
        if size.width <= 0 || size.height <= 0, let v = fallback, v.width > 0, v.height > 0 {
            size = CGSize(width: v.width, height: v.height)
        }
        guard size.width > 0, size.height > 0, area.width > 0, area.height > 0 else { return CGRect(origin: .zero, size: area) }
        if fills { return CGRect(origin: .zero, size: area) }
        let scale = min(area.width / size.width, area.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (area.width - fitted.width) / 2, y: (area.height - fitted.height) / 2, width: fitted.width, height: fitted.height)
    }
}

/// An AVPlayerLayer in a view, handed to the controller for Picture in Picture.
struct VideoSurface: UIViewRepresentable {
    let controller: PlayerController
    let fills: Bool

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = .black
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

/// The current lines over the picture, sized from the picture's height
/// like the Mac draws them, lifted above the controls when they show.
struct SubtitleLayer: View {
    let lines: [SubtitleLine]
    let pictureRect: CGRect
    let scale: Double
    let lift: CGFloat

    var body: some View {
        let height = Double(pictureRect.height)
        ZStack(alignment: .bottom) {
            Color.clear
            VStack(spacing: height * 0.006) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    OutlinedText(
                        text: line.text,
                        size: SubtitleLine.fontSize(role: line.role, pictureHeight: height) * scale,
                        outline: SubtitleLine.outlineWidth(pictureHeight: height) * scale,
                        opacity: line.role == .main ? 0.96 : 0.8
                    )
                }
            }
            .frame(maxWidth: pictureRect.width * 0.92)
            .padding(.bottom, height * 0.05 + lift)
            .animation(.easeOut(duration: 0.2), value: lift)
        }
        .frame(width: pictureRect.width, height: pictureRect.height)
        .position(x: pictureRect.midX, y: pictureRect.midY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Copies of the glyphs around a circle make the outline, faded as one layer
/// so overlaps do not darken.
struct OutlinedText: View {
    let text: String
    let size: Double
    let outline: Double
    let opacity: Double

    var body: some View {
        let label = Text(text)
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
