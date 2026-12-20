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
            if activeState == .key {
                FeedbackGlass(workspace: workspace, dropHint: nil)
                    .allowsHitTesting(workspace.toast != nil)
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

    func updateNSView(_ view: AccessorView, context: Context) {}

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
            window.backgroundColor = .black
            Self.enableFullScreen(in: window)
            window.tabbingMode = .disallowed
            window.isMovableByWindowBackground = true
            window.acceptsMouseMovedEvents = true
            observe(window)
            restoreFrame(of: window)
        }

        /// Keep the system green button (including its tiling menu). SwiftUI
        /// can reapply scene defaults after attachment or when reopening.
        static func enableFullScreen(in window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen) else { return }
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
                    if let window = note.object as? NSWindow { self?.playerWindow.windowDidChangeFullScreen(window) }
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
                        if let window { Self.enableFullScreen(in: window) }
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
        for button in buttons(in: window) where button.alphaValue != 1 {
            button.alphaValue = 1
        }
    }

    private static func button(at point: CGPoint, in window: NSWindow) -> NSButton? {
        // Full screen has its own title bar, revealed by the system.
        guard !window.styleMask.contains(.fullScreen) else { return nil }
        // Called for every mouse move. Use the current native frames without
        // allocating a button list or caching coordinates across resizes.
        for kind in kinds {
            guard let button = window.standardWindowButton(kind), button.window === window, !button.isHidden else { continue }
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

/// When the window's own controls show: with AVKit's, whose bar shows while
/// the pointer moves over the picture and for `ControlBarClearance.restSeconds`
/// after, and while the video is paused. They also stay while their menu is
/// open or the pointer is on them, and always while there is no picture
/// (no bar to go with, and the transcript is still worth opening).
enum PlayerOverlayVisibility {
    static func isShown(
        hasPicture: Bool, pointerInside: Bool, movedRecently: Bool, isPlaying: Bool,
        menuIsOpen: Bool, isHovered: Bool
    ) -> Bool {
        !hasPicture || menuIsOpen || isHovered
            || ControlBarClearance.controlsShown(pointerInside: pointerInside, movedRecently: movedRecently, isPlaying: isPlaying)
    }

    /// The pointer goes with them when they fade during playback, as AVKit
    /// hides it with its bar, until it moves again.
    static func hidesPointer(wasShown: Bool, isShown: Bool, isPlaying: Bool, pointerInside: Bool, windowIsKey: Bool) -> Bool {
        wasShown && !isShown && isPlaying && pointerInside && windowIsKey
    }

    /// The window's own buttons (close, minimise, zoom) fade with the rest,
    /// as QuickTime's title bar does, so a playing picture has nothing on it.
    /// In full screen they live in the system's reveal at the top instead.
    static func showsWindowButtons(controlsShown: Bool, isFullScreen: Bool) -> Bool {
        controlsShown || isFullScreen
    }
}

/// What AVKit's floating bar lacks: the subtitle menu (原文 / 译文 / 双语 /
/// 关闭 and the layers) and the transcript. One small glass capsule in the
/// top-right corner, below the band of the window's buttons: AVKit's bar is
/// centred at the bottom, Live Text's button sits at the bottom too, the
/// window's buttons are at the top left and the resume notice under them.
/// Monochrome symbols at the size of AVKit's, and the same shape of glass.
///
/// It appears and fades with AVKit's bar (`PlayerOverlayVisibility`). Faded,
/// it is gone from the view tree, glass and all, so nothing stays drawn and
/// nothing takes clicks. Reduce Transparency draws a solid plate in place of
/// the glass, and Reduce Motion keeps the fade short (`FeedbackLook`).
struct PlayerWindowControls: View {
    let session: PlaybackSession
    let chrome: PlayerChrome
    let playerWindow: PlayerWindowModel
    let hasPicture: Bool
    /// The step of the task still making the subtitles, said instead of "none".
    let inProgress: String?
    @State private var isHovered = false
    @State private var cursorHiddenByPlayer = false
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    /// AVKit's floating controls: symbols of about this size in glass this tall.
    static let height: CGFloat = 40
    static let symbolSize: CGFloat = 17

    private var look: FeedbackLook {
        FeedbackLook(reduceTransparency: reduceTransparency, reduceMotion: reduceMotion, increasedContrast: contrast == .increased)
    }

    private var isShown: Bool {
        !hasPicture || (!chrome.pictureControlsHidden && (
            chrome.controlsShown(isPlaying: session.isPlaying)
                || (chrome.pointerInside && isHovered) || chrome.pointerOverWindowButtons
        ))
    }

    var body: some View {
        ZStack {
            if isShown {
                buttons
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(isShown)
        .accessibilityHidden(!isShown)
        .animation(look.animation, value: isShown)
        .onDisappear(perform: restorePointer)
        .onChange(of: isShown) { wasShown, shown in
            let window = playerWindow.window
            if PlayerOverlayVisibility.hidesPointer(
                wasShown: wasShown, isShown: shown, isPlaying: session.isPlaying,
                pointerInside: chrome.pointerInside, windowIsKey: window?.isKeyWindow == true
            ) {
                NSCursor.setHiddenUntilMouseMoves(true)
                cursorHiddenByPlayer = true
            } else if shown {
                restorePointer()
            }
            if !shown { isHovered = false }
        }
        // Also when the window opens: the pointer is usually still over the
        // main window, so nothing would change to fade them.
        .onChange(of: isShown, initial: true) { _, shown in
            fadeWindowButtons(shown: shown)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { note in
            guard note.object as? NSWindow === playerWindow.window else { return }
            chrome.leaveWindow()
            isHovered = false
            restorePointer()
            fadeWindowButtons(shown: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            guard note.object as? NSWindow === playerWindow.window else { return }
            chrome.leaveWindow()
            isHovered = false
            restorePointer()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            guard note.object as? NSWindow === playerWindow.window else { return }
            fadeWindowButtons(shown: isShown)
        }
        // A menu of this window (this one's, AVKit's speed menu, a context
        // menu) keeps them, as AVKit keeps its bar; the menu bar's does not.
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { note in
            guard let menu = note.object as? NSMenu, !Self.isInMenuBar(menu),
                  playerWindow.window?.isKeyWindow == true else { return }
            chrome.menuTrackingChanged(menu, tracking: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { note in
            guard let menu = note.object as? NSMenu else { return }
            chrome.menuTrackingChanged(menu, tracking: false)
        }
    }

    private func restorePointer() {
        guard cursorHiddenByPlayer else { return }
        NSCursor.setHiddenUntilMouseMoves(false)
        cursorHiddenByPlayer = false
    }

    private var buttons: some View {
        HStack(spacing: 0) {
            SubtitleMenu(session: session, inProgress: inProgress)
                .labelStyle(.iconOnly)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .frame(width: Self.height, height: Self.height)
                .contentShape(.circle)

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
        .onHover { isHovered = $0 }
    }

    /// Fade out with the picture controls. Reveal without a transition so
    /// the buttons are already usable when the pointer reaches them.
    private func fadeWindowButtons(shown: Bool, retry: Bool = true) {
        guard let window = playerWindow.window else {
            // The window is attached a moment after the page first appears.
            if retry { DispatchQueue.main.async { fadeWindowButtons(shown: isShown, retry: false) } }
            return
        }
        let visible = PlayerOverlayVisibility.showsWindowButtons(
            controlsShown: shown, isFullScreen: window.styleMask.contains(.fullScreen)
        )
        if visible {
            PlayerWindowButtons.reveal(in: window)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = reduceMotion ? 0.15 : 0.3
                PlayerWindowButtons.buttons(in: window).forEach { $0.animator().alphaValue = 0 }
            }
        }
    }

    private static func isInMenuBar(_ menu: NSMenu) -> Bool {
        var current: NSMenu? = menu
        while let menu = current {
            if menu === NSApp.mainMenu { return true }
            current = menu.supermenu
        }
        return false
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
