import Foundation

/// Whether the transcript follows the playing cue. No clocks and no views:
/// the player reports touches and what is on screen, and asks what may move.
public struct TranscriptFollow: Equatable, Sendable {
    /// Lines up with the playing cue as it changes.
    public private(set) var isFollowing = true
    /// On the way back after browsing. The other lines stay readable until
    /// it lands, and nothing may turn the scroll into a jump.
    public private(set) var isReturning = false
    /// A finger on the list, or the list still coasting after one.
    public private(set) var isTouched = false
    /// Changes with every return and every touch, so what was scheduled for
    /// an earlier one is dropped.
    public private(set) var turn = 0

    /// Untouched this long, with the cue off screen, it goes back by itself.
    public static let idleDelay: TimeInterval = 6
    /// How long the way back takes.
    public static let returnDuration: TimeInterval = 0.45

    public init() {}

    /// `browses` once the finger moves the list; resting on it only holds
    /// off going back alone.
    public mutating func touchBegan(browses: Bool = true) {
        turn += 1
        isTouched = true
        guard browses else { return }
        isFollowing = false
        isReturning = false
    }

    public mutating func touchSettled() {
        guard isTouched else { return }
        isTouched = false
        turn += 1
    }

    /// Asked for, or after idling. A second ask on the way changes nothing.
    public mutating func returnToCurrent() {
        guard !isFollowing else { return }
        turn += 1
        isFollowing = true
        isReturning = true
        isTouched = false
    }

    /// The return started at `turn` has arrived.
    public mutating func landed(_ turn: Int) {
        guard turn == self.turn else { return }
        isReturning = false
    }

    /// 回到当前句 is worth showing: browsing, and the cue is out of sight.
    public func offersReturn(currentVisible: Bool) -> Bool { !isFollowing && !currentVisible }

    /// May go back by itself once idle. Following again ends the browsing,
    /// so each browsing gets one at the most.
    public func mayReturnAlone(currentVisible: Bool, isPlaying: Bool, hasReadingFocus: Bool) -> Bool {
        offersReturn(currentVisible: currentVisible) && isPlaying && !isTouched && !hasReadingFocus
    }

    /// The scroll for a changed target; nil places it at once. `cues` is how
    /// far the playing cue moved, `cueDuration` the pace of ordinary follow.
    /// On the way back a new cue or a row's late measurement bends the
    /// scroll and never cuts it short.
    public func scrollDuration(cues: Int, cueDuration: TimeInterval, reduceMotion: Bool) -> TimeInterval? {
        if reduceMotion { return nil }
        if isReturning { return Self.returnDuration }
        return (1...2).contains(abs(cues)) ? cueDuration : nil
    }

    /// Enough of a row shows to be read: half of it, or one line of a tall one.
    public static func isReadable(top: Double, bottom: Double, visibleTop: Double, visibleBottom: Double) -> Bool {
        guard bottom > top else { return false }
        let shown = min(bottom, visibleBottom) - max(top, visibleTop)
        return shown >= min((bottom - top) / 2, 44)
    }
}

/// The controls under the upright transcript, as a drawer: up, down by
/// themselves while watching, or put down to read the whole transcript.
public struct PlayerDrawer: Equatable, Sendable {
    public enum Position: Equatable, Sendable {
        case controls
        /// Down after a while untouched; any touch brings them back.
        case resting
        /// Put down from the handle; only the handle brings them back.
        case reading
    }

    public private(set) var position = Position.controls
    /// 0 up … 1 down, while a finger holds the handle.
    public private(set) var pulled: Double = 0
    public private(set) var isHeld = false

    public init() {}

    public var showsControls: Bool { position == .controls }

    /// 0 up … 1 down. Slide, fade, backing and the transcript's lower edge
    /// all read this one value.
    public var progress: Double { showsControls ? pulled : 1 }

    public mutating func wake() {
        if position == .resting { position = .controls }
    }

    public mutating func rest() {
        guard position == .controls, !isHeld else { return }
        position = .resting
    }

    public mutating func setReading(_ on: Bool) {
        position = on ? .reading : .controls
        pulled = 0
        isHeld = false
    }

    /// The transcript went: nothing left to make room for.
    public mutating func reset() { setReading(false) }

    public mutating func hold(translation: Double, height: Double) {
        guard height > 0 else { return }
        isHeld = true
        // Reading, the drawer is out of sight: it comes up on release.
        if position == .controls { pulled = min(1, max(0, translation / height)) }
    }

    public mutating func release(translation: Double, velocity: Double, height: Double) {
        guard isHeld else { return }
        setReading(Self.settlesDown(from: position == .reading, translation: translation, velocity: velocity, height: height))
    }

    /// Cancelled by the system: back to where it was.
    public mutating func cancelHold() {
        pulled = 0
        isHeld = false
    }

    /// Where the drag was heading a moment after the finger left.
    static func settlesDown(from down: Bool, translation: Double, velocity: Double, height: Double) -> Bool {
        let heading = translation + velocity * 0.15
        let threshold = min(height * 0.35, 80)
        return down ? heading > -threshold : heading > threshold
    }
}

/// Who answers the volume keys. iOS shows its own indicator unless a system
/// volume view is on screen, so that view exists exactly while the app's
/// volume row does: one indicator, never both and never none.
public enum VolumeFeedback: Equatable, Sendable {
    case app, system

    public init(rowShown: Bool, sceneActive: Bool, attached: Bool) {
        self = rowShown && sceneActive && attached ? .app : .system
    }
}
