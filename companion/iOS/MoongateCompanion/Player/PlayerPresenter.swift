import Foundation
import Observation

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

    func present(_ next: PlayerController) {
        background?.end()
        background = nil
        if let current = controller, current !== next { current.end() }
        controller = next
    }

    /// The player screen closed.
    func close() {
        guard let current = controller else { return }
        controller = nil
        if current.isPictureInPictureActive {
            background = current
        } else {
            current.end()
        }
    }

    /// Picture in Picture asked for the full player.
    func restore(_ controller: PlayerController) {
        guard self.controller == nil else { return }
        if background === controller { background = nil }
        self.controller = controller
    }
}
