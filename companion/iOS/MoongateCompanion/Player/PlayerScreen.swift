import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit

/// The player. Upright it is a watch page: the picture on top, then the
/// title, the clock, the transport, the subtitle switch and the subtitles
/// rolling like lyrics (or what to watch next). Turned sideways the picture
/// fills the screen and the controls float over it. One tree for both, so
/// the picture keeps playing through a rotation. Always dark.
struct PlayerScreen: View {
    let controller: PlayerController
    /// Starts the videos offered under 接下来; it lives here so it outlasts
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

private struct PlayerPage: View {
    @Bindable var controller: PlayerController
    let launcher: PlaybackLauncher
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var fills = false
    @State private var skipFlash: SkipFlash?
    @State private var dragDown: CGFloat = 0
    @State private var stageWidth: CGFloat = 0
    /// Top of the sideways control row, in screen points: subtitles stay
    /// above it while the controls show.
    @State private var controlsTop: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            VStack(spacing: 0) {
                if !landscape {
                    PortraitTopBar(controller: controller, close: close, enterFullScreen: { rotate(to: .landscapeRight) })
                        .simultaneousGesture(swipeDownToClose)
                }
                stage(landscape: landscape, safeArea: geo.safeAreaInsets)
                    .frame(height: landscape ? nil : min(geo.size.width * 9 / 16, geo.size.height * 0.4))
                    .frame(maxHeight: landscape ? .infinity : nil)
                if !landscape {
                    PortraitPanel(controller: controller, launcher: launcher)
                }
            }
            .background { Backdrop(item: controller.item, landscape: landscape) }
            .offset(y: dragDown)
            .statusBarHidden(landscape)
            .persistentSystemOverlays(landscape && !controlsVisible ? .hidden : .automatic)
            .onChange(of: landscape) { showControls() }
        }
        .onAppear { showControls() }
        .onDisappear { hideTask?.cancel() }
        .onChange(of: controller.isPlaying) { _, playing in
            if playing { scheduleHide() } else { showControls(autoHide: false) }
        }
        // A pick from a menu keeps the controls up a little longer.
        .onChange(of: controller.subtitleMode) { showControls() }
        .onChange(of: controller.subtitleSize) { showControls() }
        .onChange(of: controller.rate) { showControls() }
        .onChange(of: voiceOver) { showControls() }
    }

    // MARK: Picture

    private func stage(landscape: Bool, safeArea: EdgeInsets) -> some View {
        let fill = fills && landscape
        // Sideways the picture runs under the rounded corners and the island;
        // the controls and the subtitles stay clear of them.
        let insets = landscape ? safeArea : EdgeInsets()
        return ZStack {
            GeometryReader { geo in
                let bounds = CGRect(origin: .zero, size: geo.size)
                let picture = PictureGeometry.rect(picture: controller.presentationSize, fallback: controller.file.video, in: geo.size, fills: fill)
                let visible = picture.intersection(bounds)
                ZStack {
                    Color.black
                    VideoSurface(controller: controller, fills: fill)
                    if controller.isPreparing {
                        PosterFrame(item: controller.item, rect: visible)
                    }
                    SubtitleLayer(
                        // Out of sync while loading, hidden by the dimmed failure, absent in the small window.
                        lines: controller.isPreparing || controller.failure != nil || controller.isPictureInPictureActive ? [] : controller.currentLines,
                        area: visible,
                        bottom: subtitleBottom(visible: visible, bounds: bounds, insets: insets, originY: geo.frame(in: .global).minY, landscape: landscape),
                        maxWidth: min(visible.width * 0.92, bounds.width - insets.leading - insets.trailing - 16),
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
            } else if controller.isLoading, !(landscape && controlsVisible) {
                // Sideways with the controls up, the play button turns into the spinner instead.
                Spinner()
            }
            if let flash = skipFlash {
                SkipFlashView(flash: flash)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: flash.forward ? .trailing : .leading)
                    .padding(.horizontal, stageWidth * 0.12)
                    .allowsHitTesting(false)
            }
            if landscape {
                LandscapeControls(
                    controller: controller,
                    visible: controlsVisible || controller.failure != nil,
                    close: close,
                    exitFullScreen: { rotate(to: .portrait) },
                    interacted: { showControls() },
                    reportTop: { controlsTop = $0 }
                )
            }
            if controller.failure != nil {
                FailureMessage(text: model.isOnline ? "视频没有加载出来" : "连不上 Mac，视频没有加载出来", retry: controller.retry)
            }
        }
        .contentShape(.rect)
        .gesture(
            SpatialTapGesture(count: 2)
                .onEnded { skipFromDoubleTap(at: $0.location) }
                .exclusively(before: TapGesture().onEnded { if landscape { toggleControls() } })
        )
        .simultaneousGesture(
            MagnifyGesture().onEnded { value in
                withAnimation(.easeInOut(duration: 0.2)) { fills = value.magnification > 1 }
            },
            including: landscape ? .all : .subviews
        )
        .simultaneousGesture(swipeDownToClose, including: landscape ? .subviews : .all)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stageWidth = $0 }
    }

    /// The lowest the last subtitle line may sit: the Mac's 5 % margin, at
    /// least 16 pt above the home indicator, and sideways above the
    /// controls while they show (upright no control sits on the picture).
    private func subtitleBottom(visible: CGRect, bounds: CGRect, insets: EdgeInsets, originY: CGFloat, landscape: Bool) -> CGFloat {
        var bottom = min(visible.maxY - visible.height * 0.05, bounds.maxY - insets.bottom - 16)
        if landscape, controlsVisible, let top = controlsTop { bottom = min(bottom, top - originY - 8) }
        return max(bottom, visible.minY)
    }

    // MARK: Gestures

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
        if controlsVisible && controller.isPlaying && !voiceOver {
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
        // VoiceOver needs the controls to stay where it found them.
        guard !voiceOver else { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, controller.isPlaying, controller.scrubTime == nil, controller.failure == nil else { return }
            withAnimation(.easeIn(duration: 0.3)) { controlsVisible = false }
        }
    }

    // MARK: Actions

    private func close() {
        hideTask?.cancel()
        PlayerPresenter.shared.close()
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

// MARK: - Upright

/// Every upright control lives in this bar, so the picture under it stays
/// clean and the subtitles never meet a button.
private struct PortraitTopBar: View {
    let controller: PlayerController
    let close: () -> Void
    let enterFullScreen: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            GlassIconButton(symbol: "chevron.down", label: "关闭", action: close)
            Spacer()
            if controller.isPictureInPicturePossible || controller.isPictureInPictureActive {
                GlassIconButton(
                    symbol: controller.isPictureInPictureActive ? "pip.exit" : "pip.enter",
                    label: controller.isPictureInPictureActive ? "退出画中画" : "画中画"
                ) { controller.togglePictureInPicture() }
            }
            GlassIconButton(symbol: "arrow.up.left.and.arrow.down.right", label: "全屏", action: enterFullScreen)
        }
        .padding(.horizontal, Theme.margin)
        .padding(.bottom, 10)
        .contentShape(.rect)
    }
}

private struct PortraitPanel: View {
    @Bindable var controller: PlayerController
    let launcher: PlaybackLauncher

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(controller.item.title)
                        .font(.title3.bold())
                        .lineLimit(2)
                    if let site = controller.item.site {
                        Text(site).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)

                Scrubber(controller: controller)

                HStack(spacing: 0) {
                    Spacer()
                    TransportButton(symbol: "gobackward.10", size: 26, label: "后退 10 秒") { controller.skip(by: -10) }
                    Spacer()
                    TransportButton(symbol: controller.intendsToPlay ? "pause.fill" : "play.fill", size: 40, label: controller.intendsToPlay ? "暂停" : "播放") { controller.togglePlay() }
                    Spacer()
                    TransportButton(symbol: "goforward.10", size: 26, label: "前进 10 秒") { controller.skip(by: 10) }
                    Spacer()
                }

                SubtitleRow(controller: controller)
            }
            .padding(.horizontal, Theme.margin)
            .padding(.top, 16)

            below
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The space under the controls is never empty: the subtitles to read
    /// along, or what to watch next when there are none to show.
    @ViewBuilder private var below: some View {
        if controller.isLoadingSubtitles, SubtitlePreferences.mode != .off {
            ProgressView()
        } else if controller.subtitleMode != .off, let subtitles = controller.subtitles, !subtitles.cues.isEmpty {
            RollingSubtitles(controller: controller, subtitles: subtitles)
        } else {
            UpNext(current: controller.item, launcher: launcher)
        }
    }
}

/// The choice people reach for most, one tap away under the picture; size
/// and speed sit one tap further, behind "Aa".
private struct SubtitleRow: View {
    @Bindable var controller: PlayerController

    var body: some View {
        HStack(spacing: 12) {
            if controller.availableModes.count > 1 {
                Picker("字幕", selection: $controller.subtitleMode) {
                    ForEach(controller.availableModes, id: \.self) { Text(controller.modeName($0)).tag($0) }
                }
                .pickerStyle(.segmented)
            } else {
                Spacer()
            }
            OptionsMenu(controller: controller, includeModes: false)
        }
    }
}

/// The subtitles as Apple Music shows lyrics: the line being spoken is
/// bright and a little larger, the rest dim. It follows the video until the
/// person scrolls away; tapping a line jumps there.
private struct RollingSubtitles: View {
    let controller: PlayerController
    let subtitles: RemoteSubtitles
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var following = true
    private let anchor = UnitPoint(x: 0.5, y: 0.25)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(subtitles.cues.indices, id: \.self) { index in
                        TranscriptLine(lines: controller.transcriptLines(at: index), current: index == controller.transcriptIndex) {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            following = true
                            controller.seek(to: subtitles.cues[index].start + 0.01)
                        }
                        .id(index)
                    }
                }
                .padding(.vertical, 24)
            }
            .contentMargins(.horizontal, Theme.margin, for: .scrollContent)
            .scrollIndicators(.hidden)
            .mask {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08), .init(color: .black, location: 0.85), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting, following { withAnimation(.easeOut(duration: 0.2)) { following = false } }
            }
            .onChange(of: controller.transcriptIndex) { _, index in
                guard following, let index else { return }
                scroll(proxy, to: index)
            }
            .onAppear {
                if let index = controller.transcriptIndex { proxy.scrollTo(index, anchor: anchor) }
            }
            .overlay(alignment: .bottom) {
                if !following {
                    Button("回到当前") {
                        withAnimation(.easeOut(duration: 0.2)) { following = true }
                        scroll(proxy, to: controller.transcriptIndex ?? 0)
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.glass)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                }
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int) {
        if reduceMotion {
            proxy.scrollTo(index, anchor: anchor)
        } else {
            withAnimation(.smooth(duration: 0.45)) { proxy.scrollTo(index, anchor: anchor) }
        }
    }
}

private struct TranscriptLine: View {
    let lines: [ShownLine]
    let current: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.text)
                        .typesettingLanguage(line.language ?? Locale.Language(identifier: "und"), isEnabled: line.language != nil)
                        .font(line.role == .main ? .title3.weight(.bold) : .body.weight(.medium))
                        .foregroundStyle(line.role == .main ? HierarchicalShapeStyle.primary : .secondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .opacity(current ? 1 : 0.35)
            .scaleEffect(current ? 1 : 0.94, anchor: .leading)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: current)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("从这句开始播放")
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

/// Other ready videos, the ones in progress first, then the newest unseen.
/// Tapping one plays it in place of this one.
private struct UpNext: View {
    @Environment(AppModel.self) private var model
    let current: RemoteItem
    let launcher: PlaybackLauncher

    var body: some View {
        let items = Self.pick(from: model.items, excluding: current.id, positions: model.positions)
        if !items.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("接下来")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(items) { item in
                        Button { launcher.play(item, model: model) } label: {
                            UpNextRow(item: item, progress: model.positions.position(for: item.id)?.fraction)
                        }
                        .buttonStyle(PressableCard())
                    }
                }
                .padding(.vertical, 20)
            }
            .contentMargins(.horizontal, Theme.margin, for: .scrollContent)
            .scrollIndicators(.hidden)
        }
    }

    static func pick(from items: [RemoteItem], excluding id: String, positions: PositionStore) -> [RemoteItem] {
        func rank(_ item: RemoteItem) -> Int {
            if positions.position(for: item.id) != nil { return 0 }
            return positions.isWatched(item.id) ? 2 : 1
        }
        let ready = items.filter { item in
            guard item.id != id, item.state == .ready else { return false }
            if case .play = PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders) { return true }
            return false
        }
        return Array(ready.sorted { (rank($0), $1.addedAt) < (rank($1), $0.addedAt) }.prefix(6))
    }
}

private struct UpNextRow: View {
    let item: RemoteItem
    let progress: Double?

    var body: some View {
        HStack(spacing: 12) {
            Color.clear
                .aspectRatio(Theme.cardAspect, contentMode: .fit)
                .overlay { CoverImage(item: item, points: 128) }
                .overlay(alignment: .bottom) {
                    if let progress, progress > 0 { WatchedLine(fraction: progress).padding(6) }
                }
                .clipShape(.rect(cornerRadius: Theme.cardRadius))
                .frame(width: 128)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(RemoteWording.infoLine(item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Sideways

private struct LandscapeControls: View {
    @Bindable var controller: PlayerController
    let visible: Bool
    let close: () -> Void
    let exitFullScreen: () -> Void
    let interacted: () -> Void
    let reportTop: (CGFloat) -> Void

    var body: some View {
        ZStack {
            // Keeps white controls readable over a bright picture.
            LinearGradient(stops: [.init(color: .black.opacity(0.55), location: 0), .init(color: .clear, location: 0.25), .init(color: .clear, location: 0.65), .init(color: .black.opacity(0.6), location: 1)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    GlassIconButton(symbol: "xmark", label: "关闭", action: close)
                    Text(controller.item.title)
                        .font(.headline)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if controller.isPictureInPicturePossible || controller.isPictureInPictureActive {
                        GlassIconButton(
                            symbol: controller.isPictureInPictureActive ? "pip.exit" : "pip.enter",
                            label: controller.isPictureInPictureActive ? "退出画中画" : "画中画"
                        ) { controller.togglePictureInPicture() }
                    }
                }
                Spacer(minLength: 0)
                HStack(spacing: 48) {
                    TransportButton(symbol: "gobackward.10", size: 34, label: "后退 10 秒") { controller.skip(by: -10); interacted() }
                    TransportButton(symbol: controller.intendsToPlay ? "pause.fill" : "play.fill", size: 52, label: controller.intendsToPlay ? "暂停" : "播放", loading: controller.isLoading) { controller.togglePlay(); interacted() }
                    TransportButton(symbol: "goforward.10", size: 34, label: "前进 10 秒") { controller.skip(by: 10); interacted() }
                }
                // The failure message takes the middle of the screen.
                .opacity(controller.failure == nil ? 1 : 0)
                .allowsHitTesting(controller.failure == nil)
                Spacer(minLength: 0)
                VStack(spacing: 6) {
                    HStack(spacing: 12) {
                        Spacer()
                        OptionsMenu(controller: controller, includeModes: true)
                        GlassIconButton(symbol: "arrow.down.right.and.arrow.up.left", label: "退出全屏", action: exitFullScreen)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { reportTop($0) }
                    Scrubber(controller: controller, onChange: interacted)
                }
            }
            .padding(8)
        }
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .accessibilityHidden(!visible)
    }
}

// MARK: - Shared parts

/// A round glass button the size of a system bar button.
private struct GlassIconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(label)
    }
}

/// Upright: "Aa" for size and speed (the segmented control holds the
/// subtitle choice). Sideways: the subtitle bubble holds all three, as in
/// the TV app. Without subtitles it is just the speed.
private struct OptionsMenu: View {
    @Bindable var controller: PlayerController
    let includeModes: Bool

    var body: some View {
        let hasSubtitles = controller.availableModes.count > 1 || controller.isLoadingSubtitles
        Menu {
            PlaybackOptions(controller: controller, includeModes: includeModes, hasSubtitles: hasSubtitles)
        } label: {
            Group {
                if !hasSubtitles {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                } else if includeModes {
                    Image(systemName: "captions.bubble")
                } else {
                    // textformat.size draws 大小 in Chinese; Books' "Aa" reads at a glance.
                    Text(verbatim: "Aa")
                }
            }
            .font(.body.weight(.semibold))
            .frame(width: 44, height: 44)
            .contentShape(.circle)
        }
        .menuStyle(.button)
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(!hasSubtitles ? "播放速度" : (includeModes ? "字幕" : "字号和播放速度"))
    }
}

/// Subtitle mode, size and speed as menu sections with check marks; each
/// pick applies at once while the video plays.
private struct PlaybackOptions: View {
    @Bindable var controller: PlayerController
    let includeModes: Bool
    let hasSubtitles: Bool

    private static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        if includeModes, controller.availableModes.count > 1 {
            Section("字幕") {
                Picker("字幕", selection: $controller.subtitleMode) {
                    ForEach(controller.availableModes, id: \.self) { Text(controller.modeName($0)).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
        if hasSubtitles {
            Section("字号") {
                Picker("字号", selection: $controller.subtitleSize) {
                    ForEach(SubtitleSize.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            // Changed least often: one level down, showing the current speed.
            speedPicker.pickerStyle(.menu)
        } else {
            Section("播放速度") {
                speedPicker.pickerStyle(.inline).labelsHidden()
            }
        }
    }

    private var speedPicker: some View {
        Picker(selection: $controller.rate) {
            ForEach(Self.rates, id: \.self) { rate in
                Text(rate == 1 ? "正常" : "\(rate.formatted(.number.precision(.fractionLength(0...2))))×").tag(rate)
            }
        } label: {
            Label("播放速度", systemImage: "gauge.with.dots.needle.67percent")
        }
    }
}

private struct TransportButton: View {
    let symbol: String
    let size: CGFloat
    let label: String
    /// Shows the spinner in the button's place, as the system player does.
    var loading = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if loading {
                    ProgressView().controlSize(.large).tint(.white)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: size, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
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
private struct Scrubber: View {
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
                Text("−" + Format.clock(max(duration - shown, 0)))
            }
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(dragging ? 0.95 : 0.6))
        }
        .animation(.spring(duration: 0.25), value: dragging)
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityValue("已播放 \(RemoteWording.duration(shown) ?? "0 秒")，共 \(RemoteWording.duration(duration) ?? "0 秒")")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: controller.skip(by: 10)
            case .decrement: controller.skip(by: -10)
            @unknown default: break
            }
        }
    }
}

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
                        .opacity(0.55)
                    LinearGradient(colors: [.black.opacity(0.2), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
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
            .glassEffect(.regular, in: .circle)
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
/// line resting on `bottom`.
private struct SubtitleLayer: View {
    let lines: [ShownLine]
    let area: CGRect
    let bottom: CGFloat
    let maxWidth: CGFloat
    let scale: Double

    var body: some View {
        let height = Double(area.height)
        let span = max(0, bottom - area.minY)
        VStack(spacing: 4 * scale) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let size = Self.fontSize(line.role, pictureHeight: height) * scale
                OutlinedText(
                    text: line.text,
                    language: line.language,
                    size: size,
                    // The Mac's outline is 1/13 of the main size.
                    outline: max(1, size / 13),
                    opacity: line.role == .main ? 0.96 : 0.8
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
