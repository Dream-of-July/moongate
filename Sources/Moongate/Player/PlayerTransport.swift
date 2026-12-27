import Observation
import SwiftUI

/// The contract between the player's engine (picture, input, visibility) and
/// the look of its controls. The engine owns every decision about time,
/// focus and when the controls show; the bar only draws `PlayerTransportState`
/// and calls `PlayerTransportActions`. Nothing in the bar keeps a timer.

/// Playback time for drawing, apart from the session so that a tick redraws
/// the scrubber and its labels, not the page.
@MainActor
@Observable
final class PlayerClock {
    /// Seconds from the start. While scrubbing this is the thumb's position.
    var seconds: Double = 0
}

/// What the bar draws. A value: equal states draw the same bar.
struct PlayerTransportState: Equatable {
    var isPlaying = false
    /// nil until the length is known: the scrubber is then disabled.
    var duration: Double?
    /// 0...1.
    var volume: Double = 1
    var isMuted = false
    var speed: Float = 1
    /// The video has subtitle lines to step between.
    var canStepLines = false
    /// False for a picture the app draws itself: the system cannot send it.
    var canAirPlay = true
    var isFullScreen = false
    var showsTranscript = false
}

@MainActor
struct PlayerTransportActions {
    var togglePlayback: () -> Void = {}
    /// Seconds, negative goes back.
    var skip: (Double) -> Void = { _ in }
    /// true: the next subtitle line, false: the previous one.
    var stepLine: (Bool) -> Void = { _ in }
    /// The thumb was pressed or moved. The engine seeks as fast as the
    /// picture can follow and never queues seeks.
    var scrub: (Double) -> Void = { _ in }
    /// The thumb was released: the engine lands exactly here.
    var endScrub: (Double) -> Void = { _ in }
    var setVolume: (Double) -> Void = { _ in }
    var toggleMute: () -> Void = {}
    var setSpeed: (Float) -> Void = { _ in }
    var toggleTranscript: () -> Void = {}
    var toggleFullScreen: () -> Void = {}
    /// The subtitle line at a time, for the scrubber's preview. nil: none.
    var lineText: (Double) -> String? = { _ in nil }
    /// The picture at a time, for the same preview. nil: the words alone.
    var frames: PlayerPreviewFrames?
    /// The picture's proportions, known before its first small picture.
    var pictureSize: CGSize?
    /// The words are already in the picture.
    var pictureHasLine = false
}

/// Why the controls must stay while playing, whatever the idle clock says.
enum PlayerControlsHold: Hashable {
    /// The pointer is over a control.
    case hover
    /// A control is being dragged.
    case drag
    /// The line at another place shows over the bar, where the subtitle is.
    case preview
    /// A menu or popover of the player is open.
    case menu
    /// Keyboard focus is in the controls, which then take some keys themselves.
    case focus, buttonFocus, volumeFocus
    /// VoiceOver is in the controls.
    case accessibility
}
