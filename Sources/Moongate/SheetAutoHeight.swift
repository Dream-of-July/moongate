import AppKit
import SwiftUI

extension View {
    /// Keeps a sheet as tall as its content when options expand or messages
    /// appear.
    ///
    /// This app is linked as a macOS 14 program. For those, macOS updates the
    /// sheet's size limits when the content changes but leaves the window as it
    /// is, which cuts off the title and the buttons. Remove this once the
    /// minimum system is macOS 26; sheets then follow their content.
    func sheetFollowsContentHeight() -> some View {
        background(SheetHeightFollower())
    }
}

struct SheetHeightFollower: NSViewRepresentable {
    func makeNSView(context: Context) -> FollowerView { FollowerView() }

    func updateNSView(_ view: FollowerView, context: Context) { view.scheduleFit() }

    /// The height a sheet should change to, or nil when it should stay. Equal
    /// limits mean the content has one fixed height; anything else is a sheet
    /// the person may resize.
    static func fittingHeight(current: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat? {
        guard minimum > 0, abs(maximum - minimum) < 1, abs(current - minimum) >= 1 else { return nil }
        return minimum
    }

    final class FollowerView: NSView {
        override func layout() {
            super.layout()
            scheduleFit()
        }

        func scheduleFit() {
            // The window's limits are updated after this layout pass.
            DispatchQueue.main.async { [weak self] in self?.fit() }
        }

        private func fit() {
            guard let window, window.sheetParent != nil else { return }
            let content = window.contentRect(forFrameRect: window.frame)
            guard let height = SheetHeightFollower.fittingHeight(
                current: content.height,
                minimum: window.contentMinSize.height,
                maximum: window.contentMaxSize.height
            ) else { return }
            var frame = window.frame
            frame.size.height += height - content.height
            frame.origin.y = window.frame.maxY - frame.height
            window.setFrame(frame, display: true)
        }
    }
}
