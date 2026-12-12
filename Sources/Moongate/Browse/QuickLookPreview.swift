import AppKit
import QuickLookUI
import SwiftUI

/// Quick Look for the library, shared by the grid and the list: Space opens the panel on
/// the selected videos' files, Space again closes it, and an open panel follows the
/// selection, as in Finder.
///
/// The panel asks the responder chain who controls it. The grid's collection view is in
/// that chain and answers for its preview; the list is a SwiftUI table with no view of its
/// own there, so its preview joins the chain behind the window (`install(in:)`).
final class QuickLookPreview: NSResponder, QLPreviewPanelDataSource {
    private(set) var previewed: [URL] = []

    /// The panel shows this preview's files.
    var isShowing: Bool {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() else { return false }
        return panel.isVisible && panel.dataSource === self
    }

    /// Space: closes the panel when it shows these files, else opens it on `urls`. Beeps
    /// when nothing selected has a file.
    func toggle(_ urls: @autoclosure () -> [URL]) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible, panel.dataSource === self {
            panel.orderOut(nil)
            return
        }
        previewed = urls()
        guard !previewed.isEmpty else { return NSSound.beep() }
        panel.makeKeyAndOrderFront(nil)
        // Should no responder have answered for the panel (the chain was changed under
        // us), show the files anyway rather than an empty panel.
        DispatchQueue.main.async { [weak self] in
            guard let self, panel.isVisible, panel.dataSource == nil, !self.previewed.isEmpty else { return }
            panel.dataSource = self
            panel.reloadData()
        }
    }

    /// The selection changed: an open preview shows the new files.
    func refresh(_ urls: @autoclosure () -> [URL]) {
        guard isShowing, let panel = QLPreviewPanel.shared() else { return }
        let urls = urls()
        guard !urls.isEmpty, urls != previewed else { return }
        previewed = urls
        panel.reloadData()
    }

    /// The panel belongs to the app, so it would outlive the view it shows files for.
    func close() {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
              panel.dataSource === self else { return }
        panel.orderOut(nil)
        panel.dataSource = nil
    }

    // MARK: Panel control

    func begin(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.reloadData()
    }

    func end(_ panel: QLPreviewPanel) {
        if panel.dataSource === self { panel.dataSource = nil }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { begin(panel) }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { end(panel) }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewed.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewed.indices.contains(index) ? previewed[index] as NSURL : nil
    }

    // MARK: Responder chain

    /// Puts the preview right behind `window` in the responder chain, where a window
    /// controller would be, so the panel finds it whatever view has the keyboard.
    func install(in window: NSResponder) {
        guard !Self.chain(after: window).contains(where: { $0 === self }) else { return }
        nextResponder = window.nextResponder
        window.nextResponder = self
    }

    /// Takes the preview out of `window`'s responder chain again.
    func uninstall(from window: NSResponder) {
        var current: NSResponder = window
        while let next = current.nextResponder {
            if next === self {
                current.nextResponder = nextResponder
                break
            }
            current = next
        }
        nextResponder = nil
    }

    private static func chain(after window: NSResponder) -> [NSResponder] {
        var responders: [NSResponder] = []
        var current = window.nextResponder
        while let responder = current, !responders.contains(where: { $0 === responder }) {
            responders.append(responder)
            current = responder.nextResponder
        }
        return responders
    }
}

/// Keeps a `QuickLookPreview` in the responder chain of the window the view is in, and
/// closes its panel when the view leaves the window.
struct QuickLookPreviewHost: NSViewRepresentable {
    let preview: QuickLookPreview

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.preview = preview
        return view
    }

    func updateNSView(_ view: HostView, context: Context) {}

    static func dismantleNSView(_ view: HostView, coordinator: ()) {
        view.detach()
    }

    final class HostView: NSView {
        var preview: QuickLookPreview?
        private weak var hostWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== hostWindow else { return }
            detach()
            guard let window, let preview else { return }
            preview.install(in: window)
            hostWindow = window
        }

        func detach() {
            guard let preview else { return }
            preview.close()
            if let hostWindow { preview.uninstall(from: hostWindow) }
            hostWindow = nil
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
