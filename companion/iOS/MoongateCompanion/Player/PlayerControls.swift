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
    let action: () -> Void
}

/// "…": speed, Picture in Picture where the phone can, and full screen.
struct MoreMenu: View {
    let controller: PlayerController
    let fullScreen: FullScreenItem
    let activity: ControlsActivity
    var isShown = true

    private static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        PlayerMenu(title: "更多", symbol: "ellipsis", isShown: isShown, presented: activity.menu, items: items) { isPressed in
            GlassCircle(glass: .clear) { Image(systemName: "ellipsis") }
                .opacity(isPressed ? 0.75 : 1)
        }
    }

    private func items() -> [UIMenuElement] {
        let controller = controller
        let fullScreen = fullScreen
        let current = controller.rate
        // Changed least often: one level down, its row showing the speed.
        var elements: [UIMenuElement] = [
            UIMenu(
                title: "播放速度",
                subtitle: Self.rateName(current),
                image: UIImage(systemName: "gauge.with.dots.needle.67percent"),
                children: Self.rates.map { rate in
                    UIAction(title: Self.rateName(rate), state: rate == current ? .on : .off) { _ in controller.rate = rate }
                }
            ),
        ]
        if controller.isPictureInPicturePossible || controller.isPictureInPictureActive {
            let active = controller.isPictureInPictureActive
            elements.append(UIAction(title: active ? "退出画中画" : "画中画", image: UIImage(systemName: active ? "pip.exit" : "pip.enter")) { _ in
                controller.togglePictureInPicture()
            })
        }
        elements.append(UIAction(
            title: fullScreen.isOn ? "退出全屏" : "全屏",
            image: UIImage(systemName: fullScreen.isOn ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        ) { _ in fullScreen.action() })
        return elements
    }

    private static func rateName(_ rate: Float) -> String {
        "\(rate.formatted(.number.precision(.fractionLength(0...2))))×"
    }
}

// MARK: - Subtitles

/// 字幕: 双语 / 原文 / 中文 / 关闭, and under them 字幕大小, as the TV app
/// puts the subtitle choice behind one button. Off while there is nothing
/// to choose. Over the picture it is a glass circle; under the transport a
/// bare symbol, filled while subtitles show.
struct SubtitleMenu: View {
    enum Look { case glass, bare }

    let controller: PlayerController
    let look: Look
    let activity: ControlsActivity
    var isShown = true

    var body: some View {
        let on = controller.hasSubtitles && controller.subtitleMode != .off
        let symbol = on ? "captions.bubble.fill" : "captions.bubble"
        PlayerMenu(
            title: RemoteWording.subtitlesTitle,
            value: controller.hasSubtitles ? controller.modeName(controller.subtitleMode) : nil,
            symbol: symbol,
            isEnabled: controller.hasSubtitles,
            isShown: isShown,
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
        let modes = controller.availableModes.map { mode in
            UIAction(title: controller.modeName(mode), state: mode == controller.subtitleMode ? .on : .off) { _ in
                controller.subtitleMode = mode
            }
        }
        let sizes = SubtitleSize.allCases.map { size in
            UIAction(title: size.label, state: size == controller.subtitleSize ? .on : .off) { _ in
                controller.subtitleSize = size
            }
        }
        return [
            // The button already says 字幕; only the size section needs a title.
            UIMenu(options: .displayInline, children: modes),
            UIMenu(title: RemoteWording.subtitleSizeTitle, options: .displayInline, children: sizes),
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
        }
        .buttonStyle(PlayerIconStyle(isOn: on))
        .disabled(!controller.hasSubtitles)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityShowsLargeContentViewer()
    }
}

/// A bare symbol in a 44 pt target, for the row under the transport, the
/// way Music draws lyrics and the queue: bright while on, quieter while off.
struct PlayerIcon<Content: View>: View {
    var isOn = false
    var isPressed = false
    @ViewBuilder let content: Content
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .labelStyle(.iconOnly)
            .font(.system(size: 21, weight: .medium))
            .foregroundStyle(.white.opacity(opacity))
            .frame(width: ControlMetrics.height, height: ControlMetrics.height)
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

    func makeBody(configuration: Configuration) -> some View {
        PlayerIcon(isOn: isOn, isPressed: configuration.isPressed) { configuration.label }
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
        let skip: CGFloat = sideways ? 34 : 30
        let main: CGFloat = sideways ? 54 : 48
        HStack(spacing: sideways ? 56 : 0) {
            gap
            TransportButton(symbol: "gobackward.10", size: skip, label: "后退 10 秒") {
                controller.skip(by: -10)
                interacted()
            }
            gap
            TransportButton(
                symbol: controller.intendsToPlay ? "pause.fill" : "play.fill",
                size: main,
                label: controller.intendsToPlay ? "暂停" : "播放",
                // Sideways the spinner takes the play button's place, as in the system player.
                loading: sideways && controller.isLoading
            ) {
                controller.togglePlay()
                interacted()
            }
            gap
            TransportButton(symbol: "goforward.10", size: skip, label: "前进 10 秒") {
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

private struct TransportButton: View {
    let symbol: String
    let size: CGFloat
    let label: String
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
            .frame(width: max(ControlMetrics.height, size * 1.6), height: max(ControlMetrics.height, size * 1.6))
            .contentShape(.circle)
        }
        .buttonStyle(TransportPressStyle())
        .foregroundStyle(.white)
        .accessibilityLabel(label)
        .accessibilityShowsLargeContentViewer()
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
    func shownWithControls(_ isShown: Bool) -> some View {
        opacity(isShown ? 1 : 0)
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
            .opacity(isShown ? 1 : 0)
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
