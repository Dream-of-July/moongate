import AppKit
import AVFoundation
import Foundation
import MoongateCore
import Observation

/// The player window: one at a time, for every video the app plays.
///
/// Playing a video shows it here, opening the window when it is closed and
/// replacing what it shows when it is open; the main window stays on its
/// page. The window itself is a SwiftUI `Window` scene (`PlayerWindowScene`),
/// so there is never a second one. This model is what the two windows share:
/// the video, the row its Up Next picks from, and the inspector beside the
/// picture with the transcript.
@MainActor
@Observable
final class PlayerWindowModel {
    static let shared = PlayerWindowModel()

    /// What showing a video does to the window.
    enum Transition: Equatable {
        /// The window was closed: it opens with the video.
        case opens
        /// The window shows another video: the new one takes its place.
        case replaces
        /// It already shows this video: it comes to the front, and the play
        /// request starts it again where asked.
        case keeps
    }

    /// The video in the window; nil while it is closed.
    private(set) var itemID: UUID? {
        didSet { if itemID != oldValue { browse?.workspace.playerItemID = itemID } }
    }
    /// The row the video was played from, in its order: what Up Next picks from.
    private(set) var upNextOrder: [UUID] = []
    /// Changes whenever the page starts afresh: another video, or the window
    /// opened again. SwiftUI keeps a closed window's state for when it opens
    /// again, so the page is keyed on this and never brings back an old session.
    private(set) var pageID = UUID()
    /// The window's content is on screen.
    private(set) var isOpen = false
    /// The inspector beside the picture: transcript, screen text and the
    /// video's information. Remembered for the next video and the next launch.
    var showsInspector: Bool {
        didSet {
            guard showsInspector != oldValue else { return }
            defaults.set(showsInspector, forKey: Self.showsInspectorKey)
            // A request no one took goes when the inspector closes.
            if !showsInspector { inspectorRequest = nil }
        }
    }
    /// For the inspector: show a tab, perhaps search the transcript.
    private(set) var inspectorRequest: InspectorRequest?

    /// The main window's model: the library, the positions, the commands.
    @ObservationIgnored private(set) weak var browse: BrowseModel?
    /// The window, once its content is in it (`PlayerWindowAccessor`).
    @ObservationIgnored private(set) weak var window: NSWindow?
    /// Opens the scene; registered by a view that has `openWindow`.
    @ObservationIgnored private var openScene: (() -> Void)?
    /// The main window's Trash confirmation and import panel, which it owns.
    @ObservationIgnored var requestTrash: ([UUID]) -> Void = { _ in }
    @ObservationIgnored var importVideos: () -> Void = {}
    /// Brings the main window forward for what only it shows: its sheets,
    /// the Trash confirmation, a video's page.
    @ObservationIgnored let showMainWindow: @MainActor () -> Void
    /// The picture's size, read once before the window first opens so its
    /// first frame fits the video (`PlayerWindowFrame.initial`).
    @ObservationIgnored private(set) var openingVideoSize: CGSize?
    @ObservationIgnored var loadVideoSize: (URL) async -> CGSize? = { await PlayerWindowFrame.videoSize(of: $0) }
    /// The app comes forward with the window (tests leave it where it is).
    @ObservationIgnored var activateApp: () -> Void = { NSApplication.shared.activate() }
    /// Counts the `show` calls, so a slow size read never opens the window
    /// for a video that was replaced meanwhile.
    @ObservationIgnored private var showGeneration = 0
    @ObservationIgnored private var fullScreenTransition = PlayerFullScreenTransition()
    @ObservationIgnored let defaults: UserDefaults

    static let showsInspectorKey = "playerWindow.showsInspector"

    init(
        defaults: UserDefaults = .standard,
        showMainWindow: @escaping @MainActor () -> Void = { MainWindowPresenter.shared.show() }
    ) {
        self.defaults = defaults
        self.showMainWindow = showMainWindow
        showsInspector = defaults.bool(forKey: Self.showsInspectorKey)
    }

    // MARK: Showing a video

    func attach(_ browse: BrowseModel) {
        if let previous = self.browse, previous.workspace !== browse.workspace {
            previous.workspace.playerItemID = nil
            previous.workspace.invalidateSubtitleSearchContext()
        }
        self.browse = browse
        browse.workspace.playerItemID = itemID
    }

    func registerSceneOpener(_ openScene: @escaping () -> Void) {
        self.openScene = openScene
    }

    /// Shows `id` from the row `upNext`, opening the window or replacing what
    /// it shows, and brings it to the front. `videoURL` is the file it will
    /// play: its picture's size sets the window's very first frame.
    @discardableResult
    func show(_ id: UUID, upNext: [UUID], videoURL: URL?) -> Transition {
        let transition = Self.transition(isOpen: isOpen, showing: itemID, next: id)
        itemID = id
        upNextOrder = upNext
        if transition != .keeps { pageID = UUID() }
        showGeneration += 1
        let generation = showGeneration
        guard transition == .opens, PlayerWindowFrame.saved(in: defaults) == nil, let videoURL else {
            openWindow()
            return transition
        }
        // The very first time: the frame follows the picture, so read its size first.
        Task { [weak self] in
            let size = await self?.loadVideoSize(videoURL)
            guard let self, generation == self.showGeneration else { return }
            self.openingVideoSize = size
            self.openWindow()
        }
        return transition
    }

    /// One window: shown while it is open, closed and replaced otherwise.
    nonisolated static func transition(isOpen: Bool, showing current: UUID?, next: UUID) -> Transition {
        guard isOpen, let current else { return .opens }
        return current == next ? .keeps : .replaces
    }

    /// Up Next: the next video plays in the same window, from the same row.
    func showNext(_ id: UUID) {
        guard itemID != id else { return }
        itemID = id
        pageID = UUID()
    }

    /// The next video of the row that plays here, after the one shown.
    func upNextItemID(playsHere: (UUID) -> Bool) -> UUID? {
        guard let itemID else { return nil }
        return UpNext.next(after: itemID, in: upNextOrder, canPlay: playsHere)
    }

    /// Brings the window forward, or opens its scene. The app comes forward
    /// with it: playing from the phone or the Dock's menu starts here too.
    private func openWindow() {
        if let window, window.isVisible {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let openScene {
            openScene()
        } else {
            return
        }
        activateApp()
    }

    /// Closes the window, as its close button does.
    func close() {
        // A faded close button is disabled by AppKit, including for Esc.
        guard let window else { return }
        PlayerWindowButtons.reveal(in: window)
        window.performClose(nil)
    }

    // MARK: The window's life

    func attach(_ window: NSWindow) {
        if self.window !== window { fullScreenTransition.finish() }
        self.window = window
    }

    var isChangingFullScreen: Bool { fullScreenTransition.isActive(at: ProcessInfo.processInfo.systemUptime) }

    /// A different or departed window does not own this player's style.
    func idleTransportTransition(in source: NSWindow) -> Bool? {
        NativeWindowTransportOwnership.transition(owner: window.map(ObjectIdentifier.init),
                                                  requesting: ObjectIdentifier(source),
                                                  visible: source.isVisible,
                                                  changingFullScreen: fullScreenTransition.idleStatus(
                                                    at: ProcessInfo.processInfo.systemUptime
                                                  ))
    }

    func windowWillChangeFullScreen(_ source: NSWindow) {
        guard source === window else { return }
        fullScreenTransition.observedWillChange(at: ProcessInfo.processInfo.systemUptime)
    }

    func windowDidChangeFullScreen(_ source: NSWindow) {
        guard source === window else { return }
        fullScreenTransition.finish()
    }

    func requestFullScreenToggle(in source: NSWindow) {
        guard source === window, source.attachedSheet == nil, source.isVisible,
              !source.isMiniaturized, !isChangingFullScreen else { return }
        PlayerWindowAccessor.AccessorView.enableFullScreen(in: source)
        PlayerWindowButtons.reveal(in: source)
        fullScreenTransition.requested(at: ProcessInfo.processInfo.systemUptime)
        source.toggleFullScreen(nil)
    }

    func windowDidAppear() {
        isOpen = true
    }

    /// Closed: playback has stopped and its place is saved (the page's
    /// `onDisappear`); nothing is shown until the next video.
    func windowDidClose() {
        fullScreenTransition.finish()
        isOpen = false
        itemID = nil
        pageID = UUID()
        inspectorRequest = nil
        openingVideoSize = nil
    }

    /// The first frame, the very first time the window opens; later it
    /// opens where it was left (`PlayerWindowAccessor`).
    func placement(in visibleFrame: CGRect) -> CGRect {
        if let saved = PlayerWindowFrame.saved(in: defaults) {
            // Its place is set by the accessor once SwiftUI has placed it.
            return PlayerWindowFrame.centered(saved.size, in: visibleFrame)
        }
        return PlayerWindowFrame.initial(videoSize: openingVideoSize, visibleFrame: visibleFrame)
    }

    // MARK: Inspector

    /// The transcript button and View ▸ Show Inspector (⌥⌘I): showing it
    /// opens the transcript, which the button is named for.
    func toggleInspector() {
        showsInspector.toggle()
        if showsInspector, let request = BrowsePage.player.requestOnShowingInspector {
            post(request)
        }
    }

    /// Video ▸ Show Info (⌘I): the inspector's information tab.
    func showInformation() {
        showsInspector = true
        if let request = BrowsePage.player.infoRequest { post(request) }
    }

    /// Find (⌘F): the transcript's search field.
    func presentSearch() {
        showsInspector = true
        if let request = BrowsePage.player.findRequest { post(request) }
    }

    func consumeInspectorRequest(id: UUID) {
        guard inspectorRequest?.id == id else { return }
        inspectorRequest = nil
    }

    /// Hands a request to the inspector. One with a lifetime is dropped once
    /// that has passed without the inspector taking it.
    private func post(_ request: InspectorRequest) {
        inspectorRequest = request
        guard let lifetime = request.lifetime else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: lifetime)
            self?.consumeInspectorRequest(id: request.id)
        }
    }

    // MARK: The main window's part

    /// An action of the video's own (its primary action on the page that
    /// says why there is no picture). One that opens a sheet or a dialog in
    /// the main window brings that window forward first.
    func perform(_ action: LibraryWorkspaceModel.ItemAction, on id: UUID) {
        if action.presentsInMainWindow { showMainWindow() }
        browse?.perform(action, on: id)
    }

    /// Reprocessing asks for its options in the main window.
    func showReprocessOptions(for id: UUID) {
        showMainWindow()
        browse?.workspace.showReprocessOptions(for: id)
    }
}

extension LibraryWorkspaceModel.ItemAction {
    /// Opens a sheet or a page of the main window: signing in, the component
    /// sheet, the recognition fix, New Download with the link filled in.
    var presentsInMainWindow: Bool {
        switch self {
        case .fixRecognition, .login, .updateComponents, .downloadAgain:
            return true
        case .start, .pause, .resume, .continuePaid, .retry, .restart, .locateFile,
             .prepareLocalRecognition, .configureCloudRecognition, .play, .revealInFinder:
            return false
        }
    }
}

extension BrowseItemCall {
    /// What only the main window shows: a video's page, the options sheets,
    /// the Trash confirmation, and the actions above. From the player window
    /// that window comes forward first.
    var presentsInMainWindow: Bool {
        switch self {
        case .perform(let action, _): return action.presentsInMainWindow
        case .showDetail, .showQueuedOptions, .showReprocessOptions, .confirmTrash: return true
        case .chooseSubtitle, .open, .openFromBeginning, .cancelTask, .showInformation, .revealInFinder,
             .revealFiles, .copySourceLink, .setPinned, .exportSubtitleFile, .exportBurnedVideo, .revealBurnedVideo:
            return false
        }
    }
}

// MARK: - Frame

/// Where the player window opens. The very first time, at the video's shape,
/// as large as fits comfortably on the screen; after that where the person
/// left it, kept here because SwiftUI does not keep it for this window.
enum PlayerWindowFrame {
    static let key = "playerWindow.frame"
    /// A sixteen-by-nine picture of a usable size.
    static let minimumSize = CGSize(width: 480, height: 270)
    /// Of the screen's visible frame, at most.
    static let screenShare: CGFloat = 0.75
    /// A picture larger than this is not opened larger: on a big display a
    /// window filling three quarters of it is no longer a window.
    static let maximumWidth: CGFloat = 1600
    static let fallbackAspect = CGSize(width: 16, height: 9)

    /// The video's shape, as large as fits in three quarters of the visible
    /// frame (and no wider than `maximumWidth`), centred in it. Symmetric
    /// about the middle, so it holds in AppKit's and SwiftUI's coordinates.
    static func initial(videoSize: CGSize?, visibleFrame: CGRect) -> CGRect {
        let aspect = videoSize.flatMap { usableAspect($0) ? $0 : nil } ?? fallbackAspect
        let ratio = aspect.width / aspect.height
        let bound = CGSize(
            width: min(visibleFrame.width * screenShare, maximumWidth),
            height: visibleFrame.height * screenShare
        )
        var size = bound.width / bound.height > ratio
            ? CGSize(width: bound.height * ratio, height: bound.height)
            : CGSize(width: bound.width, height: bound.width / ratio)
        // A tall phone video keeps a window wide enough for the controls.
        size.width = max(size.width, minimumSize.width)
        size.height = max(size.height, minimumSize.height)
        size.width = min(size.width.rounded(), visibleFrame.width)
        size.height = min(size.height.rounded(), visibleFrame.height)
        return centered(size, in: visibleFrame)
    }

    static func centered(_ size: CGSize, in frame: CGRect) -> CGRect {
        let width = min(size.width, frame.width), height = min(size.height, frame.height)
        return CGRect(
            x: (frame.midX - width / 2).rounded(), y: (frame.midY - height / 2).rounded(),
            width: width, height: height
        )
    }

    static func saved(in defaults: UserDefaults) -> CGRect? {
        guard let text = defaults.string(forKey: key) else { return nil }
        let frame = NSRectFromString(text)
        return frame.width >= minimumSize.width / 2 && frame.height >= minimumSize.height / 2 ? frame : nil
    }

    static func save(_ frame: CGRect, in defaults: UserDefaults) {
        defaults.set(NSStringFromRect(frame), forKey: key)
    }

    /// The saved frame if enough of it is still on one of the screens (a
    /// display may have gone); otherwise nil, and SwiftUI's placement stays.
    static func restorable(_ saved: CGRect, onScreens visibleFrames: [CGRect]) -> CGRect? {
        let reachable = visibleFrames.contains { screen in
            let overlap = screen.intersection(saved)
            return !overlap.isNull && overlap.width >= 100 && overlap.height >= 60
                // The top edge, where it is dragged, is on the screen.
                && saved.maxY <= screen.maxY + 1 && saved.maxY > screen.minY + 60
        }
        return reachable ? saved : nil
    }

    private static func usableAspect(_ size: CGSize) -> Bool {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return false }
        let ratio = size.width / size.height
        return ratio.isFinite && ratio > 0
    }

    /// Fit the bounds of the actual picture, not the transformed size vector.
    /// The offset in a track's display matrix does not affect its dimensions.
    static func transformedPictureSize(_ natural: CGSize, by transform: CGAffineTransform) -> CGSize? {
        guard usableAspect(natural), [transform.a, transform.b, transform.c, transform.d].allSatisfy(\.isFinite) else { return nil }
        let orientation = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0)
        let shown = VideoGeometry(naturalSize: natural, preferredTransform: orientation).displaySize
        return usableAspect(shown) ? shown : nil
    }

    /// The picture's size as it is shown (rotation applied), or nil when it
    /// cannot be read quickly: the window then opens at sixteen by nine.
    static func videoSize(of url: URL, timeout: Duration = .milliseconds(400)) async -> CGSize? {
        await withTaskGroup(of: CGSize?.self) { group in
            group.addTask {
                let asset = AVURLAsset(url: url)
                guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                      let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform)
                else { return nil }
                return transformedPictureSize(natural, by: transform)
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}


// Native green/keyboard entry and our picture gesture share transition gating.
// Finish normally from AppKit notifications. A refused native request must not
// leave the player stuck if AppKit sends no corresponding completion.
struct PlayerFullScreenTransition {
    private enum Phase {
        case awaitingWill(until: TimeInterval)
        case nativeAnimation(until: TimeInterval)
    }
    private var phase: Phase?

    func isActive(at now: TimeInterval) -> Bool {
        switch phase {
        case .awaitingWill(let until), .nativeAnimation(let until): now < until
        case nil: false
        }
    }

    /// Fullscreen's own native callback, not a timer, certifies that AVKit
    /// can safely change its transport. An incomplete animation goes unknown.
    func idleStatus(at now: TimeInterval) -> Bool? {
        if case .nativeAnimation(let until) = phase, now >= until { return nil }
        return isActive(at: now)
    }

    // Keep queued duplicate events out for the dispatch interval, but a
    // refused request which emits no will must not eat the next real click.
    mutating func requested(at now: TimeInterval) { phase = .awaitingWill(until: now + 0.30) }

    // Spaces/display transitions have their own lifecycle once AppKit starts.
    // Normally cleared by did; a lost notification still cannot wedge forever.
    mutating func observedWillChange(at now: TimeInterval) { phase = .nativeAnimation(until: now + 12) }

    mutating func finish() { phase = nil }
}
