import AVFoundation
import MediaPlayer
import SwiftUI

/// Each layout reserves a slot. The actual system control belongs to PlayerPage,
/// so an idle toolbar or a rotation never replaces the active volume view.
struct VolumeSlot: View {
    var visible = true
    let activity: ControlsActivity

    var body: some View {
        Color.clear.frame(height: ControlMetrics.height)
            .allowsHitTesting(false)
            .anchorPreference(key: VolumePosition.self, value: .bounds) {
                VolumePosition(bounds: $0, visible: visible, activity: activity)
            }
    }
}

private struct VolumePosition: PreferenceKey {
    let bounds: Anchor<CGRect>
    let visible: Bool
    let activity: ControlsActivity

    static var defaultValue: Self? { nil }
    static func reduce(value: inout Self?, nextValue: () -> Self?) {
        if let next = nextValue() { value = next }
    }
}

extension View {
    func playerVolume(compact: Bool) -> some View {
        overlayPreferenceValue(VolumePosition.self) { slot in
            GeometryReader { proxy in
                let rect = slot.map { proxy[$0.bounds] } ?? CGRect(x: 0, y: 0, width: 154, height: 44)
                VolumeBar(compact: compact, placed: slot != nil && rect.width >= 80,
                          controlsVisible: slot?.visible == true,
                          activity: slot?.activity ?? ControlsActivity())
                    .frame(width: max(1, rect.width), height: 44)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
    }
}

/// The same volume view provides the feedback for hardware buttons. While the
/// toolbar is resting, reveal only its volume slot, without moving the picture.
private struct VolumeBar: View {
    let compact: Bool
    let placed: Bool
    let controlsVisible: Bool
    let activity: ControlsActivity
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @Environment(\.scenePhase) private var scene
    @State private var pressed = false
    @State private var holdingControls = false
    @State private var feedback = false
    @State private var endFeedback: Task<Void, Never>?

    private var shown: Bool { placed && (controlsVisible || feedback || pressed) }

    private var backdropVisible: Bool { shown && (compact || !controlsVisible) }

    var body: some View {
        HStack(spacing: compact ? 10 : 12) {
            speaker(compact ? "speaker.wave.2.fill" : "speaker.fill", leading: true)
            VolumeControl(shown: shown, compact: compact,
                          touch: touch, outputChanged: outputChanged)
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
            if !compact { speaker("speaker.wave.3.fill", leading: false) }
        }
        .padding(.horizontal, compact ? 14 : 0)
        .background {
            Capsule()
                .fill(reduceTransparency ? Color(white: 0.16) : .clear)
                .glassEffect(reduceTransparency ? .identity : .clear.tint(.black.opacity(compact ? 0.25 : 0.55)), in: .capsule)
                .padding(.horizontal, compact ? 0 : -10)
                .opacity(backdropVisible ? 1 : 0)
                .animation(fade, value: backdropVisible)
                .allowsHitTesting(false)
        }
        .accessibilityHidden(!shown)
        .allowsHitTesting(shown)
        .onChange(of: placed) { if !placed { clearFeedback() } }
        .onChange(of: scene) { if scene != .active { clearFeedback() } }
        .onChange(of: compact) { clearFeedback() }
        .onDisappear { clearFeedback() }
    }

    private var fade: Animation? { reduceMotion ? nil : .easeOut(duration: shown ? 0.12 : 0.22) }

    private func speaker(_ name: String, leading: Bool) -> some View {
        let distance: CGFloat = pressed && !reduceMotion ? (compact ? 1 : 4) : 0
        return Image(systemName: name)
            .font(.system(size: compact ? 15 : 13, weight: .semibold))
            .frame(width: 20, height: 44)
            .foregroundStyle(.white.opacity(pressed ? 1 : (compact ? 0.95 : 0.7)))
            .scaleEffect(pressed && !reduceMotion ? 1.06 : 1)
            .offset(x: leading == (direction == .leftToRight) ? -distance : distance)
            .animation(reduceMotion ? nil : .easeOut(duration: pressed ? 0.12 : 0.2), value: pressed)
            .opacity(shown ? 1 : 0)
            .animation(fade, value: shown)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }

    private func touch(_ down: Bool, cancelled: Bool) {
        guard pressed != down else { return }
        pressed = down
        if down {
            endFeedback?.cancel()
            holdingControls = controlsVisible
            if holdingControls { activity.menu(true) }
        } else if holdingControls {
            holdingControls = false
            feedback = false
            activity.menu(false)
        } else if cancelled || controlsVisible {
            feedback = false
        } else {
            // The user grabbed the transient rail. Keep the rest of the
            // toolbar asleep and start the timeout when the drag ends.
            outputChanged()
        }
    }

    private func clearFeedback() {
        endFeedback?.cancel()
        endFeedback = nil
        feedback = false
        pressed = false
        if holdingControls {
            holdingControls = false
            activity.menu(false)
        }
    }

    private func outputChanged() {
        guard placed, !pressed, scene == .active else { return }
        endFeedback?.cancel()
        if controlsVisible {
            feedback = false
            activity.interacted()
            return
        }
        feedback = true
        endFeedback = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            feedback = false
            endFeedback = nil
        }
    }
}

/// MPVolumeView owns the actual slider, value, system-volume writes, animation
/// and VoiceOver. No second rail, value estimate or programmatic volume write.
private struct VolumeControl: UIViewRepresentable {
    let shown: Bool
    let compact: Bool
    let touch: (Bool, Bool) -> Void
    let outputChanged: () -> Void

    func makeUIView(context: Context) -> Host {
        Host(frame: CGRect(x: 0, y: 0, width: 96, height: 44))
    }

    func updateUIView(_ view: Host, context: Context) {
        view.touch = touch
        view.outputChanged = outputChanged
        view.configure(shown: shown, compact: compact,
                       active: context.environment.scenePhase == .active,
                       reduced: context.environment.accessibilityReduceMotion)
    }

    final class Host: UIView {
        private let volume = MPVolumeView()
        private weak var slider: UISlider?
        private var observation: NSKeyValueObservation?
        private var trackingTouch = false
        private var shown = false
        private var active = false
        private let reveal = CALayer()
        private var compact = false
        private var recheck: Task<Void, Never>?
        var touch: (Bool, Bool) -> Void = { _, _ in }
        var outputChanged: () -> Void = {}

        override init(frame: CGRect) {
            super.init(frame: frame)
            setContentHuggingPriority(.defaultLow, for: .horizontal)
            // Set the image *before* mounting. A route change can create a
            // replacement slider before the next layout of this wrapper.
            let blank = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 7)).image { _ in }
            for state: UIControl.State in [.normal, .highlighted, .disabled, .focused] {
                volume.setVolumeThumbImage(blank, for: state)
            }
            volume.tintColor = .white
            volume.showsVolumeSlider = true
            // Fade the drawing, never the MPVolumeView or its ancestors.
            reveal.backgroundColor = UIColor.white.cgColor
            accessibilityElementsHidden = true
            reveal.opacity = 0
            layer.mask = reveal
            #if targetEnvironment(simulator)
            // Simulator has no system volume. Keep this a noninteractive hint.
            let hint = UILabel(frame: bounds)
            hint.font = .preferredFont(forTextStyle: .caption1)
            hint.textAlignment = .center
            hint.text = "Mac 音量"
            hint.textColor = .secondaryLabel
            hint.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(hint)
            #else
            addSubview(volume)
            #endif
            NotificationCenter.default.addObserver(self, selector: #selector(routeChanged),
                                                    name: AVAudioSession.routeChangeNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observation = nil
            recheck?.cancel()
            guard window != nil else {
                interruptTouch()
                return
            }
            refreshLayout()
            observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
                guard change.oldValue != change.newValue else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.window != nil, self.active, !self.trackingTouch else { return }
                    // Feedback only. The system slider already owns the reading.
                    self.outputChanged()
                }
            }
        }

        @objc nonisolated private func routeChanged() {
            Task { @MainActor [weak self] in
                guard let self, self.window != nil else { return }
                self.interruptTouch()
                self.refreshLayout()
            }
        }

        private func refreshLayout() {
            setNeedsLayout()
            // A route transition can replace the slider after didMoveToWindow.
            // Recheck briefly, without polling while the player is idle.
            recheck?.cancel()
            recheck = Task { @MainActor [weak self] in
                for delay in [16, 64, 240, 680] {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard !Task.isCancelled, let self, self.window != nil else { return }
                    self.setNeedsLayout()
                    self.layoutIfNeeded()
                }
            }
        }

        func configure(shown: Bool, compact: Bool, active: Bool, reduced: Bool) {
            if compact != self.compact || !shown { interruptTouch() }
            self.compact = compact
            accessibilityElementsHidden = !shown || !active
            if self.active != active {
                self.active = active
                if active { refreshLayout() } else { interruptTouch() }
            }
            guard self.shown != shown else { return }
            self.shown = shown
            let from = reveal.presentation()?.opacity ?? reveal.opacity
            let to: Float = shown ? 1 : 0
            reveal.removeAnimation(forKey: "visibility")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            reveal.opacity = to
            CATransaction.commit()
            if !reduced, window != nil, from != to {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = from
                fade.toValue = to
                fade.duration = shown ? 0.12 : 0.22
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                reveal.add(fade, forKey: "visibility")
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            reveal.frame = bounds.insetBy(dx: -8, dy: 0)
            volume.bounds = CGRect(origin: .zero, size: bounds.size)
            volume.center = CGPoint(x: bounds.midX, y: bounds.midY)
            volume.layoutIfNeeded()
            func findSlider(_ view: UIView) -> UISlider? {
                if let slider = view as? UISlider { return slider }
                return view.subviews.lazy.compactMap(findSlider).first
            }
            let next = findSlider(volume)
            let previous = slider
            if slider !== next {
                interruptTouch()
                slider?.removeTarget(self, action: nil, for: .allEvents)
                slider = next
                next?.addTarget(self, action: #selector(began), for: .touchDown)
                next?.addTarget(self, action: #selector(ended), for: [.touchUpInside, .touchUpOutside])
                next?.addTarget(self, action: #selector(cancelled), for: .touchCancel)
            }
            // A fixed-volume output may have a route label and no slider.
            guard let slider else { return }
            if slider !== previous || slider.sliderStyle != .thumbless {
                slider.sliderStyle = .thumbless
                slider.minimumTrackTintColor = .white
                slider.maximumTrackTintColor = .white.withAlphaComponent(0.24)
                slider.layoutIfNeeded()
            }
            let track = slider.trackRect(forBounds: slider.bounds)
            let center = slider.convert(CGPoint(x: track.midX, y: track.midY), to: volume)
            volume.center.y += volume.bounds.midY - center.y
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard active, shown, bounds.contains(point), isUserInteractionEnabled else { return nil }
            guard let slider, slider.isDescendant(of: volume), slider.isEnabled else { return nil }
            var node: UIView? = slider
            while let view = node, view !== self {
                guard !view.isHidden, view.isUserInteractionEnabled, view.alpha > 0.01 else { return nil }
                node = view.superview
            }
            return slider
        }

        @objc private func began() {
            guard !trackingTouch else { return }
            trackingTouch = true
            touch(true, false)
        }

        @objc private func ended() {
            guard trackingTouch else { return }
            trackingTouch = false
            touch(false, false)
        }

        @objc private func cancelled() {
            guard trackingTouch else { return }
            trackingTouch = false
            touch(false, true)
        }

        private func interruptTouch() {
            guard trackingTouch else { return }
            trackingTouch = false
            slider?.cancelTracking(with: nil)
            Task { @MainActor [weak self, touch] in
                if self?.trackingTouch != true { touch(false, true) }
            }
        }
    }
}
