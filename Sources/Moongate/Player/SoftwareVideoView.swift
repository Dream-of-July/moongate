import AppKit
import AVFoundation
import QuartzCore

/// The picture of a video this app decodes itself (TV4), under the subtitle
/// overlay inside AVPlayerView's content overlay. Black while the file is
/// being checked, so the player's own empty picture never shows; hidden for
/// every file the system decodes. Clicks go through to the player.
@MainActor
final class SoftwareVideoView: NSView {
    private weak var renderer: SoftwareVideoRenderer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        autoresizingMask = [.width, .height]
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// - covers: the open file is drawn here, now or once it was checked.
    func show(_ renderer: SoftwareVideoRenderer?, covers: Bool) {
        isHidden = !covers
        guard renderer !== self.renderer else { return }
        self.renderer?.containerLayer.removeFromSuperlayer()
        self.renderer = renderer
        if let renderer {
            layer?.addSublayer(renderer.containerLayer)
            renderer.layout(in: bounds)
        }
    }

    /// Only the currently mounted software drawing owns its picture geometry.
    /// This is the layer's public first-frame readiness, not an enqueue receipt
    /// and not proof that a captured frame has reached the screen.
    func transportPictureRect(for current: SoftwareVideoRenderer, in window: NSWindow) -> NSRect? {
        guard let layer, let renderer, renderer === current, self.window === window,
              !isHiddenOrHasHiddenAncestor, renderer.containerLayer.superlayer === layer,
              renderer.displayLayer.superlayer === renderer.containerLayer else { return nil }
        let fitted = renderer.geometry.videoRect(in: bounds)
        guard let rect = Self.transportRect(fitted, within: bounds, readyToDisplay: renderer.displayLayer.isReadyForDisplay)
        else { return nil }
        return convert(rect, to: nil)
    }

    nonisolated static func transportRect(_ fitted: NSRect, within bounds: NSRect, readyToDisplay: Bool) -> NSRect? {
        guard readyToDisplay, !fitted.isNull, !fitted.isInfinite, fitted.width > 1, fitted.height > 1,
              bounds.insetBy(dx: -1, dy: -1).contains(fitted) else { return nil }
        return fitted
    }

    override func layout() {
        super.layout()
        renderer?.layout(in: bounds)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        renderer?.layout(in: bounds)
    }
}
