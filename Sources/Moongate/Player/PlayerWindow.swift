import AppKit
import MoongateCore
import SwiftUI

/// The player window's scene. A SwiftUI `Window`, not an AppKit window of
/// our own: a `Window` scene is single by construction (`openWindow` on an
/// open one brings it forward), and the menu bar's commands, the inspector
/// and focus work in it as in the main window. What SwiftUI does not give it
/// is added by `PlayerWindowAccessor`: the black background, remembering its
/// frame, and dragging it by the picture.
enum PlayerWindowScene {
    static let id = "player"
}

/// The player window's content: the video it shows, or black while it has
/// none (it is closing). The page is keyed on the model's `pageID`, so every
/// video, and every opening of the window, starts a fresh session.
struct PlayerWindowRoot: View {
    @ObservedObject var model: ViewModel
    let playerWindow: PlayerWindowModel

    var body: some View {
        ZStack {
            // Under the band of the window's buttons too; the controls over
            // the picture stay below it.
            Color.black.ignoresSafeArea()
            if let browse = playerWindow.browse, let id = playerWindow.itemID {
                PlayerWindowContent(
                    itemID: id, browse: browse, workspace: browse.workspace, playerWindow: playerWindow,
                    appearance: SubtitleOverlayAppearance(settings: model.settings)
                )
                .id(playerWindow.pageID)
            }
        }
        .frame(minWidth: PlayerWindowFrame.minimumSize.width, minHeight: PlayerWindowFrame.minimumSize.height)
        .windowFullScreenBehavior(.enabled)
        // The Window menu has the title; over the picture it would never fade.
        .toolbar(removing: .title)
        .windowToolbarFullScreenVisibility(.onHover)
        .background(PlayerWindowAccessor(playerWindow: playerWindow))
        .onAppear { playerWindow.windowDidAppear() }
        .onDisappear { playerWindow.windowDidClose() }
    }
}

/// The page with what the window needs from the main window's model: the
/// menu bar's commands for its video, the transcript's Undo, and the short
/// messages of what was done from here.
private struct PlayerWindowContent: View {
    let itemID: UUID
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    let playerWindow: PlayerWindowModel
    let appearance: SubtitleOverlayAppearance
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        PlayerPage(
            itemID: itemID, browse: browse, workspace: workspace, playerWindow: playerWindow,
            appearance: appearance,
            info: { info }
        )
        // A message about what was done from this window shows here while it
        // is in front, where the person looks (the main window shows it too).
        .overlay(alignment: FeedbackGlass.alignment(on: .player)) {
            if activeState == .key, workspace.toast != nil {
                FeedbackGlass(workspace: workspace, dropHint: nil)
            }
        }
        .focusedSceneValue(\.browseCommandTarget, BrowseCommandTarget(
            browse: browse, workspace: workspace,
            requestTrash: { [playerWindow] in playerWindow.requestTrash($0) },
            showActivity: {},
            importVideos: { [playerWindow] in
                playerWindow.showMainWindow()
                playerWindow.importVideos()
            },
            player: playerWindow
        ))
    }

    /// The video's information, as the library's inspector shows it.
    @ViewBuilder
    private var info: some View {
        if let item = workspace.item(for: itemID) {
            LibraryInspector(
                item: item, processing: workspace.processing(for: itemID), workspace: workspace,
                perform: { [playerWindow, itemID] in playerWindow.perform($0, on: itemID) }
            )
            .id(item.id)
        }
    }
}

// MARK: - The window

/// Reaches the `NSWindow` under the player's content: black behind the
/// picture, full screen as a primary window, dragged by the picture as
/// QuickTime's is, and opened where it was left. SwiftUI does not remember
/// this window's frame (its restoration is off, so a closed player never
/// comes back at launch), so it is kept in the defaults here.
struct PlayerWindowAccessor: NSViewRepresentable {
    let playerWindow: PlayerWindowModel

    func makeNSView(context: Context) -> AccessorView {
        AccessorView(playerWindow: playerWindow)
    }

    func updateNSView(_ view: AccessorView, context: Context) {
        if let window = view.window { AccessorView.configureTitleBar(in: window) }
    }

    final class AccessorView: NSView {
        private let playerWindow: PlayerWindowModel
        private var observers: [NSObjectProtocol] = []
        private weak var configured: NSWindow?

        init(playerWindow: PlayerWindowModel) {
            self.playerWindow = playerWindow
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window !== configured else { return }
            configured = window
            playerWindow.attach(window)
            // Use a real title bar with native traffic lights. Only its title and
            // background are hidden; AppKit owns the top-edge reveal in a Space.
            Self.configureTitleBar(in: window)
            window.backgroundColor = .black
            Self.enableFullScreen(in: window)
            window.tabbingMode = .disallowed
            window.isMovableByWindowBackground = true
            window.acceptsMouseMovedEvents = true
            observe(window)
            restoreFrame(of: window)
        }

        static func configureTitleBar(in window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen) else { return }
            if !window.styleMask.contains(.fullSizeContentView) { window.styleMask.insert(.fullSizeContentView) }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
        }

        /// Keep the system green button (including its tiling menu). SwiftUI
        /// can reapply scene defaults after attachment, when reopening, and in
        /// full screen, where an auxiliary window cannot leave it.
        static func enableFullScreen(in window: NSWindow) {
            var behavior = window.collectionBehavior
            behavior.subtract([.fullScreenNone, .fullScreenAuxiliary])
            behavior.insert(.fullScreenPrimary)
            if behavior != window.collectionBehavior { window.collectionBehavior = behavior }
        }

        /// Once SwiftUI has placed it: SwiftUI's own placement would
        /// otherwise move it back. Hidden for that moment, so it does not jump.
        private func restoreFrame(of window: NSWindow) {
            let defaults = playerWindow.defaults
            guard let saved = PlayerWindowFrame.saved(in: defaults),
                  let frame = PlayerWindowFrame.restorable(saved, onScreens: NSScreen.screens.map(\.visibleFrame)),
                  frame != window.frame
            else { return }
            window.alphaValue = 0
            DispatchQueue.main.async {
                if !window.styleMask.contains(.fullScreen) { window.setFrame(frame, display: true) }
                window.alphaValue = 1
            }
        }

        private func observe(_ window: NSWindow) {
            observers.forEach(NotificationCenter.default.removeObserver)
            let center = NotificationCenter.default
            let beginFullScreen: @Sendable (Notification) -> Void = { [weak self] note in
                MainActor.assumeIsolated {
                    if let window = note.object as? NSWindow { self?.playerWindow.windowWillChangeFullScreen(window) }
                }
            }
            let endFullScreen: @Sendable (Notification) -> Void = { [weak self] note in
                MainActor.assumeIsolated {
                    if let window = note.object as? NSWindow {
                        self?.playerWindow.windowDidChangeFullScreen(window)
                        Self.enableFullScreen(in: window)
                    }
                }
            }
            let save: @Sendable (Notification) -> Void = { [weak self] note in
                MainActor.assumeIsolated { self?.saveFrame(of: note.object as? NSWindow) }
            }
            observers = [
                center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main, using: beginFullScreen),
                center.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main, using: beginFullScreen),
                center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main, using: endFullScreen),
                center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main, using: endFullScreen),
                center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak window] _ in
                    MainActor.assumeIsolated {
                        if let window {
                            Self.configureTitleBar(in: window)
                            Self.enableFullScreen(in: window)
                        }
                    }
                },
                center.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main, using: save),
                center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main, using: save),
                center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated {
                        self?.saveFrame(of: note.object as? NSWindow)
                        self?.playerWindow.windowDidClose()
                    }
                },
            ]
        }

        /// The frame in a window, not the screen it filled in full screen.
        private func saveFrame(of window: NSWindow?) {
            guard let window, window.isVisible, !window.styleMask.contains(.fullScreen) else { return }
            PlayerWindowFrame.save(window.frame, in: playerWindow.defaults)
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}

// MARK: - The window's own controls

/// AppKit disables standard buttons at zero alpha. Restore their alpha
/// synchronously on pointer movement, before a fast click can be dispatched.
/// Enabled state, actions, and the green button's menu stay with AppKit.
@MainActor
enum PlayerWindowButtons {
    private static let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    static func buttons(in window: NSWindow) -> [NSButton] {
        kinds.compactMap { window.standardWindowButton($0) }
    }

    static func reveal(in window: NSWindow) {
        for button in buttons(in: window) {
            if button.isHidden { button.isHidden = false }
            if button.alphaValue != 1 { button.alphaValue = 1 }
        }
    }

    static func setVisible(_ visible: Bool, in window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        let target: CGFloat = visible ? 1 : 0
        for button in buttons(in: window) where button.alphaValue != target || (visible && button.isHidden) {
            // Change the hit target immediately. Animate only the presentation.
            let from = button.layer?.presentation()?.opacity ?? Float(button.alphaValue)
            if visible { button.isHidden = false }
            button.alphaValue = target
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = from
            fade.toValue = target
            fade.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            button.layer?.add(fade, forKey: "playerVisibility")
            if !visible {
                DispatchQueue.main.asyncAfter(deadline: .now() + fade.duration) { [weak button] in
                    guard let button, button.alphaValue == 0 else { return }
                    button.isHidden = true
                }
            }
        }
    }

    private static func button(at point: CGPoint, in window: NSWindow) -> NSButton? {
        // Full screen has its own title bar, revealed by the system.
        guard !window.styleMask.contains(.fullScreen) else { return nil }
        // Called for every mouse move. Use the current native frames without
        // allocating a button list or caching coordinates across resizes.
        for kind in kinds {
            guard let button = window.standardWindowButton(kind), button.window === window else { continue }
            if button.convert(button.bounds, to: nil).contains(point) { return button }
        }
        return nil
    }

    static func contains(_ point: CGPoint, in window: NSWindow) -> Bool {
        button(at: point, in: window) != nil
    }

    /// Do not eat the first click on green when no mouse-move arrived first.
    /// Re-enable the native button before AppKit dispatches the same event.
    /// Red/yellow keep the reveal-only safeguard for an invisible target.
    static func prepareClick(at point: CGPoint, in window: NSWindow) -> Bool {
        guard let button = button(at: point, in: window) else { return false }
        if button === window.standardWindowButton(.zoomButton) {
            PlayerWindowAccessor.AccessorView.enableFullScreen(in: window)
            reveal(in: window)
            return false
        }
        return revealIfHidden(at: point, in: window)
    }

    static func revealIfHidden(at point: CGPoint, in window: NSWindow) -> Bool {
        guard let button = button(at: point, in: window), button.alphaValue == 0 else { return false }
        reveal(in: window)
        return true
    }
}

/// The website keeps its existing menu. An unavailable file still has a transcript.
struct PlayerCornerControls: View {
    let session: PlaybackSession
    let playerWindow: PlayerWindowModel
    let hasPicture: Bool
    let web: Bool
    let inProgress: String?
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    static let height: CGFloat = 40
    static let symbolSize: CGFloat = 17

    private var look: FeedbackLook {
        FeedbackLook(reduceTransparency: reduceTransparency, reduceMotion: reduceMotion, increasedContrast: contrast == .increased)
    }

    var body: some View {
        if !hasPicture {
            buttons
        }
    }

    private var buttons: some View {
        HStack(spacing: 0) {
            if web {
                SubtitleMenu(session: session, inProgress: inProgress)
                    .labelStyle(.iconOnly)
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .frame(width: Self.height, height: Self.height)
                    .contentShape(.circle)
            }

            let toggle = BrowsePage.player.inspectorToggle(isShown: playerWindow.showsInspector)
            Button(localizer.t(toggle.titleKey), systemImage: toggle.systemImage) {
                playerWindow.toggleInspector()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .frame(width: Self.height, height: Self.height)
            .contentShape(.circle)
            .help(localizer.t(toggle.titleKey))
        }
        .font(.system(size: Self.symbolSize, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, Spacing.xs)
        .modifier(PlayerControlsSurface(look: look))
    }
}

/// Glass, or the solid plate that replaces it under Reduce Transparency.
private struct PlayerControlsSurface: ViewModifier {
    let look: FeedbackLook

    func body(content: Content) -> some View {
        if look.usesGlass {
            content
                .glassEffect(.regular, in: .capsule)
                .overlay {
                    if look.showsBorder {
                        Capsule().strokeBorder(.secondary, lineWidth: look.borderWidth)
                    }
                }
        } else {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: .capsule)
                .overlay { Capsule().strokeBorder(.secondary, lineWidth: look.borderWidth) }
        }
    }
}
