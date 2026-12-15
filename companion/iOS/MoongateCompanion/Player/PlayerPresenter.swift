import Foundation
import Observation
import os
import UIKit

/// Which video is on the player screen. The root view presents the player
/// whenever `controller` is set. A video that goes on in Picture in Picture
/// after its screen closes is held in `background` until the small window
/// closes or asks for the full player back.
@MainActor
@Observable
final class PlayerPresenter {
    static let shared = PlayerPresenter()

    private(set) var controller: PlayerController?
    @ObservationIgnored private var background: PlayerController?

    /// Shows `next`, replacing whatever was playing, on screen or in the
    /// small window.
    func present(_ next: PlayerController) {
        if let background, background !== next { background.end() }
        background = nil
        if let current = controller, current !== next { current.end() }
        controller = next
    }

    /// The player screen closed: by the person, or at the end of the video.
    func close() {
        guard let current = controller else { return }
        controller = nil
        if current.isPictureInPictureActive {
            background = current
        } else {
            current.end()
        }
        Self.turnUpright()
    }

    /// Picture in Picture asked for the full player.
    func restore(_ controller: PlayerController) {
        guard self.controller == nil else { return }
        if background === controller { background = nil }
        self.controller = controller
    }

    /// The small window closed a video whose screen was already gone: let
    /// go of it now rather than at the next video.
    func ended(_ controller: PlayerController) {
        if background === controller { background = nil }
    }

    /// The video played to its end: back to where it was opened, like the
    /// TV app. In the small window it stays, so the person decides.
    func finished(_ ended: PlayerController) {
        guard !ended.isPictureInPictureActive, controller === ended else { return }
        close()
    }

    /// Browse screens are portrait only: turn back on the way out, also when
    /// the player closes sideways.
    private static func turnUpright() {
        OrientationLock.set(.portrait)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              scene.effectiveGeometry.interfaceOrientation.isLandscape else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
            Logger.player.error("Turning upright after the player failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
