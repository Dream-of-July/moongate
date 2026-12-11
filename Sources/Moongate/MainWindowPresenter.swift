import AppKit

/// Hides the main window instead of closing it, and brings it back.
///
/// Closing only orders the window out, so its SwiftUI state and every running
/// task stay as they are. Everything that needs the window (Dock icon, menu
/// commands, notification clicks, hand-offs from Settings) goes through `show`.
@MainActor
final class MainWindowPresenter {
    static let shared = MainWindowPresenter()

    /// Posted after the window was asked to come back.
    static let didShow = Notification.Name("com.moongate.mainWindow.didShow")

    private(set) weak var window: NSWindow?
    private var hidesAfterLeavingFullScreen = false
    private let activateApp: @MainActor () -> Void

    init(activateApp: @escaping @MainActor () -> Void = { NSApplication.shared.activate() }) {
        self.activateApp = activateApp
    }

    func attach(_ window: NSWindow) {
        self.window = window
    }

    /// Hidden by `hide()`; a miniaturised window is still reachable in the Dock.
    var isHidden: Bool {
        guard let window else { return false }
        return !window.isVisible && !window.isMiniaturized
    }

    func hide() {
        guard let window, !hidesAfterLeavingFullScreen else { return }
        guard window.styleMask.contains(.fullScreen) else {
            window.orderOut(nil)
            return
        }
        // Ordering out a full-screen window leaves its empty space behind.
        hidesAfterLeavingFullScreen = true
        window.toggleFullScreen(nil)
    }

    func windowDidExitFullScreen() {
        guard hidesAfterLeavingFullScreen else { return }
        // Let AppKit finish the transition; `show()` in between cancels the hide.
        DispatchQueue.main.async { [self] in
            guard hidesAfterLeavingFullScreen else { return }
            hidesAfterLeavingFullScreen = false
            window?.orderOut(nil)
        }
    }

    func windowDidFailToExitFullScreen() {
        hidesAfterLeavingFullScreen = false
    }

    /// Brings the window to the front whether it is visible, hidden or miniaturised.
    /// - Parameter openScene: Creates the window when the scene has none yet.
    func show(openScene: (() -> Void)? = nil) {
        hidesAfterLeavingFullScreen = false
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openScene?()
        }
        activateApp()
        NotificationCenter.default.post(name: Self.didShow, object: nil)
    }

    /// A click on the Dock icon. Returns whether AppKit should still do its default handling.
    func handleReopen(hasVisibleWindows: Bool) -> Bool {
        guard let window else { return true }
        guard isHidden || (window.isMiniaturized && !hasVisibleWindows) else { return true }
        show()
        return false
    }
}
