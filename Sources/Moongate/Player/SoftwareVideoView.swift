import AppKit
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

    override func layout() {
        super.layout()
        renderer?.layout(in: bounds)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        renderer?.layout(in: bounds)
    }
}
