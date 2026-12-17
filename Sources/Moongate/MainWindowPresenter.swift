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
    nonisolated static let didShow = Notification.Name("com.moongate.mainWindow.didShow")
    /// Posted once the window is really off screen. Playback goes on: videos
    /// play in their own window (`PlayerWindowModel`).
    nonisolated static let didHide = Notification.Name("com.moongate.mainWindow.didHide")

    private enum FullScreenTransition {
        case none
        case entering
        case leaving
    }

    private(set) weak var window: NSWindow?
    /// Creates the main scene. SwiftUI may restore only the Settings window at
    /// launch, so whichever scene appears first registers it.
    private var openScene: (() -> Void)?
    /// `show()` was called before there was a window or a way to create one.
    private var showsWhenPossible = false
    private var transition: FullScreenTransition = .none
    /// The window was closed in full screen and hides once it has left it.
    private var hidesAfterFullScreen = false
    private let activateApp: @MainActor () -> Void

    init(activateApp: @escaping @MainActor () -> Void = { NSApplication.shared.activate() }) {
        self.activateApp = activateApp
    }

    func attach(_ window: NSWindow) {
        self.window = window
        showsWhenPossible = false
    }

    func registerSceneOpener(_ openScene: @escaping () -> Void) {
        self.openScene = openScene
        guard showsWhenPossible, window == nil else { return }
        showsWhenPossible = false
        openScene()
    }

    /// Hidden by `hide()`; a miniaturised window is still reachable in the Dock.
    var isHidden: Bool {
        guard let window else { return false }
        return !window.isVisible && !window.isMiniaturized
    }

    var isOnScreen: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized
    }

    func hide() {
        guard let window, !hidesAfterFullScreen else { return }
        guard transition != .none || window.styleMask.contains(.fullScreen) else {
            orderOut()
            return
        }
        // Ordering out a full-screen window leaves its empty space behind.
        hidesAfterFullScreen = true
        // AppKit ignores the toggle during a transition; its end continues from here.
        if transition == .none { window.toggleFullScreen(nil) }
    }

    func windowWillEnterFullScreen() { transition = .entering }

    func windowWillExitFullScreen() { transition = .leaving }

    func windowDidEnterFullScreen() {
        transition = .none
        // Let AppKit finish the transition; `show()` in between cancels the hide.
        DispatchQueue.main.async { [self] in
            guard hidesAfterFullScreen, transition == .none else { return }
            window?.toggleFullScreen(nil)
        }
    }

    /// Also covers a failed entry: the window is back to normal either way.
    func windowDidExitFullScreen() {
        transition = .none
        DispatchQueue.main.async { [self] in
            guard hidesAfterFullScreen, transition == .none else { return }
            hidesAfterFullScreen = false
            orderOut()
        }
    }

    func windowDidFailToExitFullScreen() {
        transition = .none
        hidesAfterFullScreen = false
    }

    private func orderOut() {
        window?.orderOut(nil)
        NotificationCenter.default.post(name: Self.didHide, object: nil)
    }

    /// Brings the window to the front whether it is visible, hidden or
    /// miniaturised, and creates it when there is none.
    func show() {
        hidesAfterFullScreen = false
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let openScene {
            openScene()
        } else {
            showsWhenPossible = true
        }
        activateApp()
        NotificationCenter.default.post(name: Self.didShow, object: nil)
    }

    /// A click on the Dock icon. Returns whether AppKit should still do its default handling.
    func handleReopen(hasVisibleWindows: Bool) -> Bool {
        let needsWindow: Bool
        if let window {
            needsWindow = isHidden || (window.isMiniaturized && !hasVisibleWindows)
        } else {
            // Without a way to create it, SwiftUI's own handling is the better chance.
            needsWindow = openScene != nil
        }
        guard needsWindow else { return true }
        show()
        return false
    }
}
