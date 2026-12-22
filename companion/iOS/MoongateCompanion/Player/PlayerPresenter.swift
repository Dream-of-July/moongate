import Foundation
import Observation
import os
import UIKit

/// Which video is on the player screen. The root view presents the player
/// whenever `controller` is set. 收起 puts the screen away and keeps the
/// video playing in the bar above the tabs (`docked`) until it is opened
/// again, closed there, or another video starts. A video that goes on in
/// Picture in Picture after its screen closes is held in `background` until
/// the small window closes or asks for the full player back.
@MainActor
@Observable
final class PlayerPresenter {
    static let shared = PlayerPresenter()

    private(set) var controller: PlayerController?
    /// The video whose screen is still going away: the screen keeps showing
    /// it until the system's swipe down has shrunk it into the bar. Taken
    /// off at once, the shrinking card went blank half way and the bar
    /// appeared below it, instead of the card landing in the bar.
    private(set) var leaving: PlayerController?
    /// What the player screen shows.
    var onScreen: PlayerController? { controller ?? leaving }
    /// The player has come up over the page and not yet gone, so the tab
    /// bar under it holds still. Not while it grows or shrinks: a minimised
    /// bar opened out to its full width first, so the player came out of a
    /// bar it had not been tapped in, and on the way back the bar moved
    /// under the shrinking card, which lost it and faded half way down.
    private(set) var coversPage = false
    /// Put away with 收起, still playing in the bar above the tabs.
    private(set) var docked: PlayerController?
    /// A video is open, or plays in the bar above the tabs: the home page's
    /// featured video stays still meanwhile. One paused in the bar does not
    /// hold it.
    var isPlayingSomething: Bool { controller != nil || docked?.isPlaying == true }
    /// The video in the bar above the tabs: the docked one, and the open one
    /// too, under the player, so the player always grows out of the bar and
    /// a swipe down shrinks it back in, as Music's does.
    var inBar: PlayerController? { docked ?? (openInBar ? controller : nil) }
    /// The open video is in the bar under the player. Opened from a card it
    /// goes there only once the player covers the page: put there at once,
    /// the bar and the whole tab bar flashed up over the page before the
    /// player grew out of the card. Opened from the bar it never left it.
    private(set) var openInBar = false
    /// The bar's zoom source.
    static let barZoomID = "now-playing-bar"
    @ObservationIgnored private var background: PlayerController?
    @ObservationIgnored private var pendingCover: Task<Void, Never>?
    /// When the player screen last began to come up.
    @ObservationIgnored private var openedAt: Date?
    /// The player is still growing over the page: a second tap that lands
    /// on the page under it then is a slip, not a new choice.
    var isOpening: Bool {
        guard controller != nil, let openedAt else { return false }
        return Date().timeIntervalSince(openedAt) < 0.8
    }

    /// Shows `next`, replacing whatever was playing, on screen or in the
    /// small window.
    func present(_ next: PlayerController) {
        // From search: the keyboard goes with the page, or it would cover
        // the bar the video is put away into.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if let background, background !== next { background.end() }
        background = nil
        if let docked, docked !== next { docked.end() }
        docked = nil
        if let current = controller, current !== next {
            next.ambience.continueFrom(current.ambience)
            current.end()
        }
        if controller == nil {
            openedAt = Date()
            intoBarOnceCovered(next)
        } else if controller !== next && !coversPage {
            coverOnceUp(next)
        }
        leaving = nil
        controller = next
    }

    private func intoBarOnceCovered(_ next: PlayerController) {
        openInBar = false
        coversPage = false
        coverOnceUp(next)
    }

    private func coverOnceUp(_ next: PlayerController) {
        cancelCover()
        let delay = UIAccessibility.isReduceMotionEnabled ? Duration.milliseconds(220) : Self.openingTime
        pendingCover = Task { @MainActor [weak self, weak next] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let next, self.controller === next else { return }
            self.openInBar = true
            self.coversPage = true
            self.pendingCover = nil
        }
    }

    private func cancelCover() {
        pendingCover?.cancel()
        pendingCover = nil
    }

    /// Long enough for the player to have grown over the page.
    private static let openingTime: Duration = .milliseconds(600)

    /// 收起: the screen goes, the video plays on in the bar above the tabs
    /// (or in the small window, when that is up).
    func collapse() {
        guard let current = controller else { return }
        cancelCover()
        leaving = current
        controller = nil
        if current.isPictureInPictureActive {
            background = current
        } else if #available(iOS 26.1, *) {
            docked = current
            coversPage = false // the mini player now holds the tab bar
        } else {
            // No bar to keep it in.
            current.end()
        }
        Self.turnUpright()
    }

    /// The player screen has gone.
    func screenDismissed() {
        // An old dismissal cannot unlock the tabs under a replacement.
        guard controller == nil else { return }
        leaving = nil
        coversPage = false
    }

    /// The bar was tapped: the player comes back as it was.
    func expand() {
        guard controller == nil, let docked else { return }
        self.docked = nil
        openedAt = Date()
        openInBar = true
        coverOnceUp(docked)
        leaving = nil
        controller = docked
    }

    /// The bar's close button: the video stops and the bar goes.
    func stopDocked() {
        docked?.end()
        docked = nil
    }

    /// Removing a link also ends its media playback. Do this before clearing
    /// history, since end() records the last position.
    func removedStream(_ id: String) {
        if docked?.stream?.entry.id == id { stopDocked() }
        if controller?.stream?.entry.id == id { close() }
        if let background, background.stream?.entry.id == id {
            self.background = nil
            background.end()
        }
    }

    /// The Mac let go of the file, and this phone keeps no copy: what is in
    /// the bar or the small window could only stall.
    func removedFromMac(_ id: String) {
        if docked?.item.id == id { stopDocked() }
        if let background, background.item.id == id {
            self.background = nil
            background.end()
        }
    }

    /// The player screen closed for good, at the end of the video.
    func close() {
        guard let current = controller else { return }
        cancelCover()
        leaving = current
        controller = nil
        if current.isPictureInPictureActive {
            background = current
        } else {
            current.end()
        }
        Self.turnUpright()
    }

    /// Picture in Picture asked for the full player.
    func restore(_ candidate: PlayerController) -> Bool {
        if controller === candidate { return true }
        // Only the player we actually kept may reopen. This also covers
        // local and paired files, not just removed online links.
        guard controller == nil, background === candidate || docked === candidate else { return false }
        if background === candidate { background = nil }
        if docked === candidate { docked = nil }
        leaving = nil
        openedAt = Date()
        intoBarOnceCovered(candidate)
        controller = candidate
        return true
    }

    /// The small window closed a video whose screen was already gone: let
    /// go of it now rather than at the next video.
    func ended(_ controller: PlayerController) {
        if background === controller { background = nil }
    }

    /// The video played to its end: back to where it was opened, like the
    /// TV app. In the small window it stays, so the person decides.
    func finished(_ ended: PlayerController) {
        if docked === ended {
            stopDocked()
            return
        }
        guard !ended.isPictureInPictureActive, controller === ended else { return }
        close()
    }

    /// Browse screens are portrait only on a phone: turn back on the way
    /// out, also when the player closes sideways. A roomy screen stays as it is.
    private static func turnUpright() {
        OrientationLock.set(.portrait)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              !OrientationLock.isRoomy(scene.traitCollection),
              scene.effectiveGeometry.interfaceOrientation.isLandscape else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
            Logger.player.error("Turning upright after the player failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
