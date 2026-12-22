import AVKit
import MoongateRemoteCore
import SwiftUI
import UIKit

// The player's controls, shared by the upright page and the sideways
// overlay. Every target is at least 44 pt, round buttons over the picture
// are the shared clear glass circle, and neighbours share one size.

// MARK: - Buttons over the picture

/// 收起: closes the player, upright and sideways alike.
struct CollapseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("收起", systemImage: "chevron.down")
        }
        .buttonStyle(GlassCircleStyle(glass: .clear))
        .accessibilityShowsLargeContentViewer()
    }
}

/// The "…" menu's way into or out of full screen, for a phone whose
/// rotation is locked.
struct FullScreenItem {
    /// Sideways now: the item turns the screen back upright.
    let isOn: Bool
    /// Only a phone-sized screen turns; a roomy one is held as it is.
    var isOffered = true
    let action: () -> Void
}

/// "…": from the start, speed, Picture in Picture where the phone can and
/// full screen; then the video's own rows, as in its "…" everywhere else
/// (重新处理…, 存到手机, the link), so nothing needs a trip out of the player.
struct MoreMenu: View {
    @Environment(PlayerReading.self) private var reading
    @Environment(AppModel.self) private var model
    let controller: PlayerController
    let fullScreen: FullScreenItem
    let activity: ControlsActivity
    var isShown = true

    private static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        let item = controller.item
        let video = VideoRows(
            reprocesses: model.can(.reprocess) && model.isListedOnMac(item) && item.canReprocess == true,
            saves: !item.files.isEmpty,
            kept: model.downloads.has(item.id),
            transcribe: model.downloads.canTranscribe(item.id),
            isOnline: model.isOnline
        )
        PlayerMenu(title: "更多", symbol: "ellipsis", isShown: isShown, presented: activity.menu, items: { items(video) }) { isPressed in
            GlassCircle(glass: .clear) { Image(systemName: "ellipsis") }
                .opacity(isPressed ? 0.75 : 1)
        }
    }

    private struct VideoRows {
        let reprocesses: Bool
        let saves: Bool
        let kept: Bool
        let transcribe: Bool
        let isOnline: Bool
    }

    private func items(_ video: VideoRows) -> [UIMenuElement] {
        let controller = controller
        let fullScreen = fullScreen
        let current = controller.rate
        let item = controller.item
        var elements: [UIMenuElement] = []
        if let stream = controller.stream, stream.cloudEnabled, !stream.translationComplete {
            elements.append(UIAction(title: "停止在线翻译", image: UIImage(systemName: "stop.circle")) { _ in
                stream.stopCloud()
            })
        } else if let stream = controller.stream, stream.canOfferCloud, !stream.translationComplete {
            elements.append(UIAction(title: stream.fullTrack && stream.cues.first?.translation != nil ? "继续翻译…" : "启用在线翻译…", image: UIImage(systemName: "translate")) { _ in
                controller.requestCloudTranslation()
            })
        }
        if let stream = controller.stream, stream.web != nil {
            elements.append(UIAction(title: "重新加载原网页", image: UIImage(systemName: "arrow.clockwise")) { _ in
                stream.loadOriginalPage()
            })
        }
        if controller.currentTime > 5 {
            elements.append(UIAction(title: "从头播放", image: UIImage(systemName: "arrow.counterclockwise")) { _ in
                controller.seek(to: 0)
            })
        }
        // Changed least often: one level down, its row showing the speed.
        elements += [
            UIMenu(
                title: "播放速度",
                subtitle: Self.rateName(current),
                image: UIImage(systemName: "gauge.with.dots.needle.67percent"),
                children: Self.rates.map { rate in
                    UIAction(title: Self.rateName(rate), state: rate == current ? .on : .off) { _ in controller.rate = rate }
                }
            ),
        ]
        if controller.canShowScreenText {
            elements.append(UIAction(title: "画面翻译", image: UIImage(systemName: "text.viewfinder"),
                                     state: controller.showsScreenText ? .on : .off) { _ in
                controller.showsScreenText.toggle()
            })
        }
        if controller.isPictureInPicturePossible || controller.isPictureInPictureActive {
            let active = controller.isPictureInPictureActive
            elements.append(UIAction(title: active ? "退出画中画" : "画中画", image: UIImage(systemName: active ? "pip.exit" : "pip.enter")) { _ in
                controller.togglePictureInPicture()
            })
        }
        if fullScreen.isOffered {
            elements.append(UIAction(
                title: fullScreen.isOn ? "回到竖屏" : "全屏",
                image: UIImage(systemName: fullScreen.isOn ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            ) { _ in fullScreen.action() })
        }
        var documents: [UIMenuElement] = []
        if let subtitles = controller.subtitles, !subtitles.cues.isEmpty {
            documents.append(UIAction(title: RemoteWording.transcriptTitle, image: UIImage(systemName: "text.alignleft")) { _ in
                guard let subtitles = controller.subtitles, !subtitles.cues.isEmpty else { return }
                reading.page = .transcript(subtitles)
            })
        }
        // Same archive reader as Info. Even without subtitles, the paired
        // host may have a saved edition; the reader explains missing data.
        documents.append(UIAction(title: "AI 总结", image: UIImage(systemName: "text.document")) { _ in
            reading.showSummary(on: controller, model: model)
        })
        if !documents.isEmpty { elements.append(UIMenu(options: .displayInline, children: documents)) }
        // Then the rest of every video's menu, in its order (`ItemMenu`),
        // less two rows that belong to browsing: 信息 opens over the
        // library, not over the player, and while it plays, watching
        // decides 已看.
        var own: [UIMenuElement] = []
        if video.kept {
            if video.transcribe {
                let action = UIAction(title: "转写字幕", image: UIImage(systemName: "waveform")) { _ in
                    model.startTranscription(item.id) { controller.itemAction = $0 }
                }
                if SpeechJobs.shared.busy { action.attributes = .disabled }
                own.append(action)
            }
            // Its sheet shares or removes it.
            own.append(UIAction(title: "已存至本机", image: UIImage(systemName: "checkmark.circle")) { _ in
                controller.itemAction = .save(itemID: item.id)
            })
        } else if video.saves {
            let save = UIAction(title: "存至本机", image: UIImage(systemName: "square.and.arrow.down")) { _ in
                controller.itemAction = .save(itemID: item.id)
            }
            if !video.isOnline { save.attributes = .disabled }
            own.append(save)
        }
        if video.reprocesses {
            own.append(UIAction(title: "重新处理…", image: UIImage(systemName: "arrow.trianglehead.2.clockwise")) { _ in
                controller.itemAction = .reprocess(itemID: item.id)
            })
        }
        if !own.isEmpty { elements.append(UIMenu(options: .displayInline, children: own)) }
        if let url = item.sourceURL {
            elements.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "拷贝链接", image: UIImage(systemName: "link")) { _ in UIPasteboard.general.url = url },
                UIAction(title: "分享链接…", image: UIImage(systemName: "square.and.arrow.up")) { _ in Self.share(url) },
            ]))
        }
        return elements
    }

    /// The system's share sheet over whatever is in front.
    private static func share(_ url: URL) {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard var top = scene?.keyWindow?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
    }

    private static func rateName(_ rate: Float) -> String {
        "\(rate.formatted(.number.precision(.fractionLength(0...2))))×"
    }
}

// MARK: - Subtitles

/// Use the language of the visible text. A sideways phone only shows
/// picture captions, even if the transcript is enabled when upright.
struct SubtitleMenu: View {
    enum Look { case glass, bare }

    let controller: PlayerController
    let look: Look
    let activity: ControlsActivity
    var isShown = true
    /// How much shows while the controls are dragged away.
    var opacity: Double = 1

    private var readingTranscript: Bool { look == .bare && controller.isTranscriptShown }
    private var visibleMode: SubtitleMode { readingTranscript ? controller.transcriptMode : controller.subtitleMode }

    var body: some View {
        let on = controller.canChooseSubtitles && visibleMode != .off
        let symbol = on ? "captions.bubble.fill" : "captions.bubble"
        PlayerMenu(
            title: readingTranscript ? "字幕稿设置" : "画面字幕",
            value: controller.canChooseSubtitles ? controller.modeName(visibleMode) : nil,
            symbol: symbol,
            isEnabled: controller.canChooseSubtitles,
            // Subtitles in the picture: nothing to choose, so no button.
            isShown: isShown && !controller.subtitlesBurnedIn,
            opacity: opacity,
            presented: activity.menu,
            items: items
        ) { isPressed in
            switch look {
            case .glass:
                GlassCircle(glass: .clear) { Image(systemName: symbol) }
                    .opacity(isPressed ? 0.75 : 1)
            case .bare:
                PlayerIcon(isOn: on, isPressed: isPressed) { Image(systemName: symbol) }
            }
        }
    }

    private func items() -> [UIMenuElement] {
        let controller = controller
        let transcript = readingTranscript
        let selected = visibleMode
        let languages = controller.availableModes.filter { $0 != .off }.map { mode in
            UIAction(title: controller.modeName(mode), state: mode == selected ? .on : .off) { _ in
                if mode != selected || (mode == .original && controller.stream?.cloudEnabled == true) { controller.subtitleMode = mode }
            }
        }
        let title = transcript ? "字幕稿语言" : (selected == .off ? "画面字幕已关闭" : "画面字幕")
        let choices = UIMenu(title: title, options: .displayInline, children: languages)
        guard selected != .off else { return [choices] }

        let sizes = SubtitleSize.allCases.map { size in
            UIAction(title: size.label, state: size == controller.subtitleSize ? .on : .off) { _ in
                controller.subtitleSize = size
            }
        }
        let turnOff = UIAction(title: controller.stream?.web != nil ? "关闭应用字幕" : (transcript ? "关闭全部字幕" : "关闭画面字幕")) { _ in
            controller.subtitleMode = .off
            if transcript {
                controller.showsTranscript = false
                controller.showsScreenText = false
            }
        }
        return [
            choices,
            UIMenu(title: transcript ? "字幕稿字号" : RemoteWording.subtitleSizeTitle, options: .displayInline, children: sizes),
            UIMenu(options: .displayInline, children: [turnOff]),
        ]
    }
}

/// 字幕稿 on or off: the whole transcript under the picture, like lyrics.
struct TranscriptToggle: View {
    @Bindable var controller: PlayerController

    var body: some View {
        let on = controller.isTranscriptShown
        Button {
            controller.showsTranscript.toggle()
        } label: {
            Label(RemoteWording.transcriptTitle, systemImage: on ? "quote.bubble.fill" : "quote.bubble")
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(PlayerIconStyle(isOn: on, backsWhenOn: true))
        .disabled(!controller.hasSubtitles)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityShowsLargeContentViewer()
    }
}

/// A bare symbol in a 44 pt target, for the row under the transport, the
/// way Music draws lyrics and the queue: bright while on, quieter while off.
/// A switch also gets a light square behind it while on, as Music's lyrics
/// button does, so on and off read at a glance and it is not taken for the
/// 字幕 menu beside it, whose symbol is a bubble too.
struct PlayerIcon<Content: View>: View {
    var isOn = false
    var isPressed = false
    var backsWhenOn = false
    @ViewBuilder let content: Content
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .labelStyle(.iconOnly)
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(.white.opacity(opacity))
            .frame(width: ControlMetrics.height, height: ControlMetrics.height)
            .background {
                if backsWhenOn, isOn, isEnabled {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.white.opacity(contrast == .increased ? 0.32 : 0.2))
                        .padding(3)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isOn)
            .contentShape(.rect)
            .scaleEffect(isPressed && !reduceMotion ? 0.88 : 1)
            .animation(.spring(duration: 0.2), value: isPressed)
    }

    private var opacity: Double {
        guard isEnabled else { return 0.25 }
        if isPressed { return 0.45 }
        if isOn { return 1 }
        return contrast == .increased ? 0.85 : 0.6
    }
}

struct PlayerIconStyle: ButtonStyle {
    var isOn = false
    var backsWhenOn = false

    func makeBody(configuration: Configuration) -> some View {
        PlayerIcon(isOn: isOn, isPressed: configuration.isPressed, backsWhenOn: backsWhenOn) { configuration.label }
    }
}

// MARK: - Transport

/// Back 10 s, play or pause, forward 10 s. Upright the three spread over the
/// width, as in Now Playing; sideways they sit together in the middle.
struct TransportRow: View {
    let controller: PlayerController
    var sideways = false
    var interacted: () -> Void = {}

    var body: some View {
        // Sideways they sit on the picture, so each gets its own clear glass
        // circle as in the system player; upright they stand on the dark
        // page under the picture and stay bare symbols, as in Now Playing.
        // No GlassEffectContainer, for the reason LandscapeControls gives:
        // the circles have to fade with the controls.
        row
    }

    static let uprightSkip: CGFloat = 34
    static let uprightMain: CGFloat = 56

    private var row: some View {
        let skip: CGFloat = sideways ? 26 : Self.uprightSkip
        let main: CGFloat = sideways ? 40 : Self.uprightMain
        return HStack(spacing: sideways ? 40 : 0) {
            gap
            TransportButton(symbol: "gobackward.10", size: skip, label: "后退 10 秒", glass: sideways) {
                controller.skip(by: -10)
                interacted()
            }
            gap
            TransportButton(
                symbol: controller.intendsToPlay ? "pause.fill" : "play.fill",
                size: main,
                label: controller.intendsToPlay ? "暂停" : "播放",
                // Sideways the spinner takes the play button's place, as in the system player.
                loading: sideways && controller.isLoading,
                glass: sideways
            ) {
                controller.togglePlay()
                interacted()
            }
            gap
            TransportButton(symbol: "goforward.10", size: skip, label: "前进 10 秒", glass: sideways) {
                controller.skip(by: 10)
                interacted()
            }
            gap
        }
    }

    @ViewBuilder private var gap: some View {
        if !sideways { Spacer(minLength: 0) }
    }
}

/// The arrow of ±10 turns the way it skips, the number stays still.
private struct SkipTurn: ViewModifier {
    let symbol: String
    let presses: Int

    func body(content: Content) -> some View {
        if symbol.hasPrefix("gobackward") {
            content.symbolEffect(.rotate.counterClockwise.byLayer, options: .speed(1.6), value: presses)
        } else if symbol.hasPrefix("goforward") {
            content.symbolEffect(.rotate.clockwise.byLayer, options: .speed(1.6), value: presses)
        } else {
            content
        }
    }
}

private struct TransportButton: View {
    let symbol: String
    let size: CGFloat
    let label: String
    var loading = false
    /// A clear glass circle behind the symbol, for the row over the picture.
    var glass = false
    let action: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Counts presses, for the arrow's turn.
    @State private var presses = 0

    var body: some View {
        let side = Self.side(size: size, glass: glass)
        let button = Button {
            presses += 1
            action()
        } label: {
            ZStack {
                if loading {
                    ProgressView().controlSize(.large).tint(.white)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: size, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .modifier(SkipTurn(symbol: symbol, presses: reduceMotion ? 0 : presses))
                }
            }
            .frame(width: side, height: side)
            .contentShape(.circle)
        }
        .foregroundStyle(.white)
        .accessibilityLabel(label)
        .accessibilityShowsLargeContentViewer()
        if glass {
            // The glass answers the press itself: no second highlight.
            button
                .buttonStyle(.plain)
                .background { if reduceTransparency { Circle().fill(Color(white: 0.16)) } }
                .glassEffect(reduceTransparency ? .identity : .clear.interactive(), in: .circle)
        } else {
            button.buttonStyle(TransportPressStyle())
        }
    }
}

extension TransportButton {
    /// The square each button takes, so the row under the transport can use
    /// the same columns.
    static func side(size: CGFloat, glass: Bool) -> CGFloat {
        // Bare, a little room around the symbol: the row's air is between
        // the groups (timeline and transport; volume and the row under it).
        max(ControlMetrics.height, size * (glass ? 1.9 : 1.35))
    }
}

/// Three views in the columns of the upright transport row: 字幕稿 under
/// back, the sound's output under play, 字幕 under forward, as Music keeps
/// lyrics, AirPlay and the queue under its transport.
struct UnderTransportRow<Leading: View, Center: View, Trailing: View>: View {
    @ViewBuilder let leading: Leading
    @ViewBuilder let center: Center
    @ViewBuilder let trailing: Trailing

    var body: some View {
        let skip = TransportButton.side(size: TransportRow.uprightSkip, glass: false)
        let main = TransportButton.side(size: TransportRow.uprightMain, glass: false)
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            leading.frame(width: skip)
            Spacer(minLength: 0)
            center.frame(width: main)
            Spacer(minLength: 0)
            trailing.frame(width: skip)
            Spacer(minLength: 0)
        }
    }
}

/// Where the sound goes, as Music's AirPlay: for AirPods, a HomePod or a
/// speaker. The picture stays here (the player allows no external
/// playback: the subtitles are drawn by the app and would not reach a TV),
/// so it lists the sound's outputs. The symbol is drawn as its neighbours
/// are; the system's own picker, under it and unseen, opens the list.
struct AudioRouteButton: View {
    var isShown = true
    /// How much shows while the controls are dragged away.
    var opacity: Double = 1
    var interacted: () -> Void = {}
    @State private var routedAway = AudioRouteButton.isRoutedAway
    @State private var opens = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PlayerIcon(isOn: routedAway) {
            Label("播放到", systemImage: "airplay.audio")
        }
        .symbolEffect(.bounce.down, options: .speed(1.5), value: reduceMotion ? 0 : opens)
        .shownWithControls(isShown, opacity: opacity)
        .frame(width: ControlMetrics.height, height: ControlMetrics.height)
        // The system's picker takes the tap, so the list is the system's,
        // but is not seen: its own symbol and shape are not this row's.
        .overlay {
            RoutePicker(isShown: isShown) {
                opens += 1
                interacted()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            Task { @MainActor in routedAway = AudioRouteButton.isRoutedAway }
        }
    }

    /// Bright while the sound goes somewhere other than the phone itself.
    private static var isRoutedAway: Bool {
        let own: Set<AVAudioSession.Port> = [.builtInSpeaker, .builtInReceiver, .headphones, .lineOut]
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { !own.contains($0.portType) }
    }

    private struct RoutePicker: UIViewRepresentable {
        let isShown: Bool
        let opened: () -> Void

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeUIView(context: Context) -> AVRoutePickerView {
            let view = AVRoutePickerView()
            view.prioritizesVideoDevices = false
            // Above the 0.01 below which a view takes no touches.
            view.alpha = 0.02
            view.delegate = context.coordinator
            view.accessibilityLabel = "播放到"
            return view
        }

        func updateUIView(_ view: AVRoutePickerView, context: Context) {
            context.coordinator.opened = opened
            // Said to UIKit itself, as for a menu (see `PlayerMenu`).
            view.isUserInteractionEnabled = isShown
            view.accessibilityElementsHidden = !isShown
        }

        final class Coordinator: NSObject, AVRoutePickerViewDelegate {
            var opened: () -> Void = {}
            func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) { opened() }
        }
    }
}

private struct TransportPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TransportPressBody(configuration: configuration)
    }
}

private struct TransportPressBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .background {
                Circle().fill(.white.opacity(configuration.isPressed ? 0.14 : 0))
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.9 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

// MARK: - Timeline

/// A capsule that thickens under the finger, with the time played and the
/// time left under it. Grab it anywhere and slide, as in the system player:
/// a touch alone never jumps.
struct PlayerScrubber: View {
    let controller: PlayerController
    var interacted: () -> Void = {}
    @State private var width: CGFloat = 0
    /// The time when the finger came down; nil when not touched.
    @State private var grabbedAt: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private static let thin: CGFloat = 6
    private static let thick: CGFloat = 12

    var body: some View {
        let duration = max(controller.duration, 0.1)
        let shown = controller.scrubTime ?? controller.currentTime
        let fraction = min(max(shown / duration, 0), 1)
        let touched = grabbedAt != nil
        let height = touched ? Self.thick : Self.thin
        VStack(spacing: 7) {
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(contrast == .increased ? 0.4 : 0.22))
                Capsule().fill(.white).frame(width: max(height, width * fraction))
            }
            .frame(height: height)
            // Room for the thick line, so the times never move.
            .frame(height: Self.thick)
            HStack {
                Text(Format.clock(shown))
                Spacer()
                Text("−" + Format.clock(max(duration - shown, 0)))
            }
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(touched ? 0.95 : (contrast == .increased ? 0.85 : 0.6)))
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
        // A 44 pt tall grip around the line and the times.
        .padding(.vertical, 8)
        .contentShape(.rect)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .gesture(drag(duration: duration))
        .animation(reduceMotion ? nil : .spring(duration: 0.25), value: touched)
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

    private func drag(duration: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if grabbedAt == nil {
                    grabbedAt = controller.currentTime
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                guard let start = grabbedAt, width > 0 else { return }
                // A finger that has not moved is a touch, not a scrub.
                if controller.scrubTime != nil || abs(value.translation.width) > 3 {
                    controller.scrubTime = min(max(start + Double(value.translation.width / width) * duration, 0), duration)
                }
                interacted()
            }
            .onEnded { _ in
                if let time = controller.scrubTime { controller.seek(to: time) }
                controller.scrubTime = nil
                grabbedAt = nil
                interacted()
            }
    }
}

// MARK: - Showing and hiding

extension View {
    /// Comes and goes with the controls: faded out, and out of reach of
    /// touches and VoiceOver while hidden. Only for SwiftUI drawing; a menu
    /// takes `isShown` instead (see `PlayerMenu`).
    func shownWithControls(_ isShown: Bool, opacity: Double = 1) -> some View {
        self.opacity(isShown ? opacity : 0)
            .allowsHitTesting(isShown)
            .accessibilityHidden(!isShown)
    }
}

// MARK: - Menus

/// A system pull-down menu that says when it opens and when it closes, so
/// the controls under it stay while it is open. SwiftUI's `Menu` reports
/// neither (its content appears once and leaves late), so a plain UIKit
/// button carries the menu over the SwiftUI drawing of it. The items are
/// built as it opens, from the state at that moment.
///
/// Hide it with `isShown`, never with an opacity or hit-testing switch on a
/// view around it: SwiftUI does not always undo those on a UIKit view, and
/// the button then stops taking touches for good (a SwiftUI `Menu` too).
struct PlayerMenu<Label: View>: View {
    let title: String
    var value: String? = nil
    let symbol: String
    var isEnabled = true
    var isShown = true
    var opacity: Double = 1
    let presented: (_ isOpen: Bool) -> Void
    let items: () -> [UIMenuElement]
    @ViewBuilder let label: (_ isPressed: Bool) -> Label
    @State private var isPressed = false

    var body: some View {
        label(isPressed)
            .disabled(!isEnabled)
            // The drawing takes no touch: its interactive glass would cancel
            // the button's. The UIKit button on top gets it and speaks for it.
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .opacity(isShown ? opacity : 0)
            // SwiftUI's own gestures see through UIKit views; this stops the
            // picture's taps here, so a tap on the button only opens the menu.
            .background { Color.clear.contentShape(.rect).allowsHitTesting(isShown) }
            .overlay {
                MenuButton(
                    title: title, value: value, symbol: symbol, isEnabled: isEnabled, isShown: isShown,
                    presented: presented, items: items, pressed: { isPressed = $0 }
                )
            }
    }
}

private struct MenuButton: UIViewRepresentable {
    let title: String
    let value: String?
    let symbol: String
    let isEnabled: Bool
    let isShown: Bool
    let presented: (Bool) -> Void
    let items: () -> [UIMenuElement]
    let pressed: (Bool) -> Void

    func makeUIView(context: Context) -> PresentingButton {
        let button = PresentingButton(type: .custom)
        button.showsMenuAsPrimaryAction = true
        // Top to bottom as built, also when the menu opens upward.
        button.preferredMenuElementOrder = .fixed
        button.showsLargeContentViewer = true
        button.addInteraction(UILargeContentViewerInteraction())
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak button] completion in
                MainActor.assumeIsolated { completion(button?.items() ?? []) }
            },
        ])
        return button
    }

    func updateUIView(_ button: PresentingButton, context: Context) {
        button.items = items
        button.presented = presented
        button.pressed = pressed
        button.isEnabled = isEnabled
        // Hidden with the controls: no touch and nothing for VoiceOver.
        button.isUserInteractionEnabled = isShown
        button.isAccessibilityElement = isShown
        button.accessibilityLabel = title
        button.accessibilityValue = value
        button.largeContentTitle = title
        button.largeContentImage = UIImage(systemName: symbol)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PresentingButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: ControlMetrics.height, height: ControlMetrics.height))
    }
}

/// Hears its menu open and close through UIControl's own hooks.
private final class PresentingButton: UIButton {
    var items: () -> [UIMenuElement] = { [] }
    var presented: (Bool) -> Void = { _ in }
    var pressed: (Bool) -> Void = { _ in }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { pressed(isHighlighted) } }
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        presented(true)
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        presented(false)
    }
}
