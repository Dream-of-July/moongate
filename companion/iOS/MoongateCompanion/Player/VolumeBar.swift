import AVFoundation
import MediaPlayer
import SwiftUI

/// The system control owns input and accessibility, including VoiceOver.
struct VolumeBar: View {
    var compact = false
    var activity: ControlsActivity
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @State private var pressed = false

    var body: some View {
        Group {
            if compact {
                HStack(spacing: 10) {
                    speaker("speaker.wave.2.fill", leading: true)
                    line.frame(width: 96)
                }
                .padding(.horizontal, 14)
                .frame(height: ControlMetrics.height)
                .background { if reduceTransparency { Capsule().fill(Color(white: 0.16)) } }
                .glassEffect(reduceTransparency ? .identity : .clear.tint(.black.opacity(0.25)), in: .capsule)
            } else {
                HStack(spacing: 12) {
                    speaker("speaker.fill", leading: true)
                    line
                    speaker("speaker.wave.3.fill", leading: false)
                }
            }
        }
        .font(.system(size: compact ? 15 : 13, weight: .semibold))
        .foregroundStyle(.white.opacity(compact ? 0.95 : 0.7))
    }

    private func speaker(_ name: String, leading: Bool) -> some View {
        let distance: CGFloat = pressed && !reduceMotion ? (compact ? 1 : 5) : 0
        return Image(systemName: name)
            .accessibilityHidden(true)
            .foregroundStyle(.white.opacity(pressed ? 1 : (compact ? 0.95 : 0.7)))
            .scaleEffect(pressed && !reduceMotion ? (compact ? 1.03 : 1.08) : 1)
            .offset(x: leading == (direction == .leftToRight) ? -distance : distance)
            .animation(reduceMotion ? nil : .easeOut(duration: pressed ? 0.12 : 0.2), value: pressed)
    }

    @ViewBuilder private var line: some View {
        #if targetEnvironment(simulator)
        // CoreSimulator has no adjustable system output.
        Label("Mac 音量", systemImage: "laptopcomputer")
            .accessibilityLabel("使用 Mac 调节音量")
            .font(.caption).lineLimit(1).minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, minHeight: 44)
        #else
        VolumeControl(compact: compact, activity: activity, pressed: $pressed)
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
        #endif
    }
}

/// Keep the native hit area stationary. The rail and its fill are decorative
/// layers behind MPVolumeView and never change the system slider's geometry.
private struct VolumeControl: UIViewRepresentable {
    let compact: Bool
    let activity: ControlsActivity
    @Binding var pressed: Bool

    func makeUIView(context: Context) -> VolumeView {
        let view = VolumeView(frame: CGRect(x: 0, y: 0, width: 96, height: 44))
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.tintColor = .white
        return view
    }

    func updateUIView(_ view: VolumeView, context: Context) {
        view.activity = activity
        view.compact = compact
        view.pressChanged = { pressed = $0 }
        view.configure(active: context.environment.scenePhase == .active,
                       reduced: context.environment.accessibilityReduceMotion)
    }

    final class VolumeView: UIView {
        var activity = ControlsActivity()
        var compact = false
        var pressChanged: (Bool) -> Void = { _ in }
        private let volume = MPVolumeView()
        private let rail = CALayer()
        private let fill = CALayer()
        private weak var control: UISlider?
        private var observation: NSKeyValueObservation?
        private var grip: (x: CGFloat, level: CGFloat)?
        private var level: CGFloat = 0
        private var active = true
        private var reduced = false
        private var systemLevel: CGFloat { CGFloat(AVAudioSession.sharedInstance().outputVolume) }

        override init(frame: CGRect) {
            super.init(frame: frame)
            rail.backgroundColor = UIColor.white.withAlphaComponent(0.22).cgColor
            rail.masksToBounds = true
            fill.backgroundColor = UIColor.white.cgColor
            layer.addSublayer(rail)
            rail.addSublayer(fill)
            addSubview(volume)
            NotificationCenter.default.addObserver(self, selector: #selector(routeChanged(_:)),
                                                    name: AVAudioSession.routeChangeNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        func configure(active: Bool, reduced: Bool) {
            guard active != self.active || reduced != self.reduced else { return }
            self.active = active
            self.reduced = reduced
            resetMotion()
        }

        @objc nonisolated private func routeChanged(_ notification: Notification) {
            Task { @MainActor [weak self] in
                guard let self, self.window != nil else { return }
                self.volume.setNeedsLayout()
                self.resetMotion()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observation = nil
            resetMotion()
            guard window != nil else { return }
            observation = AVAudioSession.sharedInstance().observe(\.outputVolume) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.window != nil, self.active,
                          self.grip == nil, self.settleAt == nil else { return }
                    self.systemChanged(to: self.systemLevel)
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            volume.frame = bounds
            volume.layoutIfNeeded()
            // Fixed-volume routes may show a route name instead of a slider.
            func findSlider(in parent: UIView) -> UISlider? {
                if let slider = parent as? UISlider { return slider }
                for child in parent.subviews {
                    if let slider = findSlider(in: child) { return slider }
                }
                return nil
            }
            let slider = findSlider(in: volume)
            if control !== slider {
                control?.removeTarget(self, action: nil, for: .allEvents)
                resetMotion()
                control = slider
                if let slider { attach(to: slider) }
            }
            paint()
        }

        private func attach(to slider: UISlider) {
            let clear = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 6)).image { _ in }
            let thumb = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 44)).image { _ in }
            for state: UIControl.State in [.normal, .highlighted, .disabled, .focused] {
                volume.setMinimumVolumeSliderImage(clear, for: state)
                volume.setMaximumVolumeSliderImage(clear, for: state)
                volume.setVolumeThumbImage(thumb, for: state)
            }
            slider.addTarget(self, action: #selector(beginVolumeDrag(_:event:)), for: .touchDown)
            slider.addTarget(self, action: #selector(moveVolumeDrag(_:event:)), for: [.touchDragInside, .touchDragOutside])
            slider.addTarget(self, action: #selector(finishVolumeDrag), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        }

        @objc private func beginVolumeDrag(_ slider: UISlider, event: UIEvent) {
            guard active, grip == nil, let touch = event.touches(for: slider)?.first else { return }
            steps.removeAll(keepingCapacity: true)
            settleAt = nil
            grip = (touch.location(in: self).x, level)
            setPressed(true)
            activity.menu(true)
        }

        @objc private func moveVolumeDrag(_ slider: UISlider, event: UIEvent) {
            guard let grip, let touch = event.touches(for: slider)?.first, slider.bounds.width > 0 else { return }
            // Use the stationary native track, never the expanding rail.
            let sign: CGFloat = effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
            let delta = sign * (touch.location(in: self).x - grip.x) / slider.bounds.width
            level = min(1, max(0, grip.level + delta))
            paint()
        }

        @objc private func finishVolumeDrag() {
            guard grip != nil else { return }
            grip = nil
            // Keep the last rendered position while the system commits the
            // gesture. Reconcile against live output, not a queued KVO value.
            settleAt = CACurrentMediaTime() + 0.07
            setPressed(false)
            activity.menu(false)
        }

        /// Critically damped, normalized to finish without a tail or overshoot.
        private struct Morph {
            let start: CFTimeInterval
            let origin: CGFloat
            let target: CGFloat

            func value(at time: CFTimeInterval) -> CGFloat {
                let t = max(0, (time - start) / (target == 1 ? 0.25 : 0.28))
                guard t < 1 else { return target }
                let x = 4.5 * t
                let fraction = (1 - (1 + x) * exp(-x)) / (1 - 5.5 * exp(-4.5))
                return origin + (target - origin) * CGFloat(fraction)
            }
        }

        private var pressure: CGFloat = 0
        private var morph: Morph?
        private var settleAt: CFTimeInterval?

        private func setPressed(_ pressed: Bool) {
            pressChanged(pressed)
            if !reduced {
                morph = Morph(start: CACurrentMediaTime(), origin: pressure, target: pressed ? 1 : 0)
            }
            if morph != nil || settleAt != nil { startClock() }
        }

        /// Overlap consecutive key repeats, cancelling the remaining travel
        /// on reversal. Never wake a sleeping portrait panel for a hardware key.
        private struct Step {
            let start: CFTimeInterval
            let delta: CGFloat

            func remaining(at time: CFTimeInterval) -> CGFloat {
                let t = CGFloat(min(1, max(0, (time - start) / 0.18)))
                return delta * (1 - t * t * (3 - 2 * t))
            }
        }

        private var steps: [Step] = []
        private var target: CGFloat = 0
        private var clock: CADisplayLink?

        private func systemChanged(to volume: CGFloat, notify: Bool = true) {
            let previous = steps.isEmpty ? level : target
            guard volume != previous else { return }
            if compact && notify { activity.interacted() }
            guard !reduced else {
                level = volume
                paint()
                return
            }
            if (volume - previous) * (previous - level) < 0 { steps.removeAll() }
            let start = steps.isEmpty ? level : previous
            steps.append(Step(start: CACurrentMediaTime(), delta: volume - start))
            target = volume
            startClock()
        }

        private func startClock() {
            guard clock == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(advanceVolume(_:)))
            clock = link
            link.add(to: .main, forMode: .common)
        }

        @objc private func advanceVolume(_ link: CADisplayLink) {
            let time = link.targetTimestamp
            if let settleAt, time >= settleAt {
                self.settleAt = nil
                systemChanged(to: systemLevel, notify: false)
            }
            if let morph {
                pressure = morph.value(at: time)
                if pressure == morph.target { self.morph = nil }
            }
            if !steps.isEmpty {
                steps.removeAll { $0.remaining(at: time) == 0 }
                level = min(1, max(0, target - steps.reduce(0) { $0 + $1.remaining(at: time) }))
            }
            paint()
            if steps.isEmpty, morph == nil, settleAt == nil {
                link.invalidate()
                clock = nil
            }
        }

        private func resetMotion() {
            clock?.invalidate()
            clock = nil
            steps.removeAll(keepingCapacity: true)
            morph = nil
            pressure = 0
            settleAt = nil
            level = systemLevel
            setNeedsLayout()
            guard grip != nil else { return }
            grip = nil
            // Route or window changes can interrupt a touch during layout.
            Task { @MainActor [weak self, pressChanged, activity] in
                guard self?.grip == nil else { return }
                pressChanged(false)
                activity.menu(false)
            }
        }

        private func paint() {
            guard let control, !control.isHidden, control.alpha > 0, window != nil else {
                rail.isHidden = true
                return
            }
            let rect = control.convert(control.bounds, to: self)
            let height = compact ? 6 + 4 * pressure : 6.5 + 8.5 * pressure
            let extensionWidth = (compact ? 2 : 7) * pressure
            let width = rect.width + 2 * extensionWidth
            let filled = width * level
            let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? width - filled : 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rail.isHidden = false
            rail.frame = CGRect(x: rect.minX - extensionWidth, y: bounds.midY - height / 2, width: width, height: height)
            rail.cornerRadius = height / 2
            fill.frame = CGRect(x: x, y: 0, width: filled, height: height)
            CATransaction.commit()
        }
    }
}
