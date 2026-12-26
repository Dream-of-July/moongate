import AppKit
import SwiftUI

/// The line of the scrubber and of the volume: thin at rest, thicker with a
/// thumb under the pointer. Drawn here because the system's slider has one
/// thickness and does not tell where the pointer is over it.
struct PlayerTransportTrack: View {
    /// 0...1.
    let fraction: Double
    let isActive: Bool
    let scale: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let thickness = (isActive ? 8 : 4) * scale
            let thumb = 14 * scale
            let x = proxy.size.width * min(max(fraction, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(contrast == .increased ? 0.45 : 0.28))
                Rectangle().fill(.white).frame(width: x)
            }
            .frame(height: thickness)
            .clipShape(.capsule)
            .overlay(alignment: .leading) {
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.35), radius: 2 * scale, y: 0.5)
                    .frame(width: thumb, height: thumb)
                    .scaleEffect(isActive ? 1 : 0.3)
                    .opacity(isActive ? 1 : 0)
                    // Its edge, not its centre, meets the ends of the line.
                    .offset(x: min(max(x - thumb / 2, 0), max(proxy.size.width - thumb, 0)))
            }
            .frame(maxHeight: .infinity)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isActive)
        }
        .opacity(isEnabled ? 1 : 0.4)
    }
}

/// Pointer input for a track. AppKit, because the window moves when its
/// background is dragged and only a view can refuse that, and because a press
/// must act at once, also in a window that is not in front.
struct PlayerTransportTrackInput: NSViewRepresentable {
    enum Phase { case moved, ended }

    /// The pointer's place in the track, nil when it left.
    let hover: (CGFloat?) -> Void
    /// The place held, inside the track, 0...1.
    let drag: (Double, Phase) -> Void
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.hover = hover
        view.drag = drag
        view.isActive = isEnabled
    }

    static func dismantleNSView(_ view: InputView, coordinator: ()) { view.finishDrag() }

    final class InputView: NSView {
        var hover: (CGFloat?) -> Void = { _ in }
        var drag: (Double, Phase) -> Void = { _, _ in }
        var isActive = true {
            didSet {
                guard oldValue, !isActive else { return }
                // Not inside SwiftUI's update.
                DispatchQueue.main.async { [weak self] in
                    self?.finishDrag()
                    self?.hover(nil)
                }
            }
        }
        /// Where the held thumb is; nil when nothing is held.
        private var held: Double?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func isAccessibilityElement() -> Bool { false }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil { finishDrag() }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self
            ))
        }

        override func mouseEntered(with event: NSEvent) { moved(event) }
        override func mouseMoved(with event: NSEvent) { moved(event) }
        override func mouseExited(with event: NSEvent) { if held == nil { hover(nil) } }

        override func mouseDown(with event: NSEvent) { press(event) }
        override func mouseDragged(with event: NSEvent) { if held != nil { press(event) } }
        override func mouseUp(with event: NSEvent) {
            guard held != nil else { return }
            press(event)
            finishDrag()
            if !bounds.contains(convert(event.locationInWindow, from: nil)) { hover(nil) }
        }

        /// The end always follows a press, whatever took the control away.
        func finishDrag() {
            guard let held else { return }
            self.held = nil
            drag(held, .ended)
        }

        private func moved(_ event: NSEvent) {
            guard isActive else { return }
            hover(place(event))
        }

        private func press(_ event: NSEvent) {
            guard isActive, bounds.width > 0 else { return }
            let x = place(event)
            let fraction = Double(x / bounds.width)
            held = fraction
            hover(x)
            drag(fraction, .moved)
        }

        private func place(_ event: NSEvent) -> CGFloat {
            min(max(convert(event.locationInWindow, from: nil).x, 0), bounds.width)
        }
    }
}
