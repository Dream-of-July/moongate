#if canImport(CDav1dShim)
import CoreMedia
import Foundation

// The renderer's two decisions, kept apart from its thread so they can be
// tested with plain numbers: when to give up on real-time playback, and
// whether a jump of the clock needs decoding to start over.

/// One evaluated window of the fallback rule.
public struct SpeedWindow: Equatable {
    /// Media seconds decoded per second of decode work.
    public var realTimeFactor: Double
    public var framesDue: Int
    public var framesLate: Int
    public var isStrike: Bool
}

public enum GiveUpReason: Equatable, CustomStringConvertible {
    /// Decoding ran at this multiple of real time.
    case slowDecode(realTimeFactor: Double)
    /// This share of the frames due arrived late.
    case lateFrames(ratio: Double)
    public var description: String {
        switch self {
        case .slowDecode(let factor): return "decode at \((factor * 100).rounded() / 100)x real time"
        case .lateFrames(let ratio): return "\((ratio * 1000).rounded() / 10)% of frames late"
        }
    }
}

/// The fallback rule while a file plays.
///
/// Speed is judged per window of `speedWindow` media seconds decoded. A
/// window is a strike when decoding ran slower than `minimumRealTimeFactor`
/// × real time, or when more than `lateFrameLimit` of the frames due in it
/// were late. `strikesToGiveUp` strikes in a row give up, once.
///
/// The speed reads high when there is head room (dav1d's threads finish
/// frames in flight while the renderer waits for the clock, so little of the
/// work is seen); near 1× the renderer never waits and it is accurate.
/// Measured: one dav1d thread on 4K60 10-bit read 1.1–1.2× with 12–28% of
/// each window's frames late, and gave up 4.5 s after playback started.
public struct KeepUpWatchdog {
    public struct Rule: Equatable {
        public var speedWindow: Double = 2.0
        public var minimumRealTimeFactor: Double = 1.25
        public var lateFrameLimit: Double = 0.10
        public var strikesToGiveUp = 2
        public init() {}
    }

    public let rule: Rule
    public let frameDuration: Double
    public private(set) var strikes = 0
    public private(set) var gaveUp = false
    private var media = 0.0, busy = 0.0, due = 0, late = 0

    public init(rule: Rule = Rule(), frameDuration: Double) {
        self.rule = rule
        self.frameDuration = frameDuration
    }

    /// A frame that was due at steady playback at 1× or slower. (After a
    /// seek the first frames are late by design, and above 1× drops are
    /// acceptable: the caller reports neither.)
    public mutating func frameDue(late isLate: Bool) {
        due += 1
        if isLate { late += 1 }
    }

    /// A seek: the frames counted so far say nothing about the new position.
    public mutating func forgetFramesDue() {
        due = 0
        late = 0
    }

    /// Decode work done: `media` seconds of video took `busy` seconds.
    /// Returns the window this completed, if any, and the reason to give up
    /// when it was the deciding strike.
    public mutating func work(media: Double, busy: Double) -> (window: SpeedWindow, giveUp: GiveUpReason?)? {
        self.media += media
        self.busy += busy
        guard self.media >= rule.speedWindow else { return nil }
        let factor = self.busy > 0 ? self.media / self.busy : .infinity
        let lateRatio = due > 0 ? Double(late) / Double(due) : 0
        let slow = factor < rule.minimumRealTimeFactor
        // Late frames only count when enough were due to mean something.
        let tooLate = Double(due) * frameDuration >= rule.speedWindow / 2 && lateRatio > rule.lateFrameLimit
        let strike = slow || tooLate
        strikes = strike ? strikes + 1 : 0
        let window = SpeedWindow(realTimeFactor: factor, framesDue: due, framesLate: late, isStrike: strike)
        self.media = 0; self.busy = 0; due = 0; late = 0
        guard strikes >= rule.strikesToGiveUp, !gaveUp else { return (window, nil) }
        gaveUp = true
        return (window, slow ? .slowDecode(realTimeFactor: factor) : .lateFrames(ratio: lateRatio))
    }
}

/// What a discontinuous move of the clock asks of the renderer.
public enum JumpPolicy {
    public enum Decision: Equatable {
        /// The layer already holds the frames for the new time.
        case carryOn
        /// Decoding towards a target this close already: aim at the new time.
        case retarget
        /// Flush and decode again from the keyframe before the new time.
        case restart
    }

    /// What the renderer has when the jump arrives.
    public struct State {
        /// The span of frames the layer still holds (nil: none).
        public var queued: (start: CMTime, end: CMTime)?
        /// A frame was enqueued since the last restart.
        public var shownSinceRestart: Bool
        /// The track ended; `queued` is no longer kept current.
        public var idleAtEnd: Bool
        /// A restart is under way towards this time (nil: no source open).
        public var restartTarget: CMTime?
        /// End of the last picture decoded since that restart.
        public var decodedThrough: CMTime?

        public init(queued: (start: CMTime, end: CMTime)?, shownSinceRestart: Bool, idleAtEnd: Bool,
                    restartTarget: CMTime?, decodedThrough: CMTime?) {
            self.queued = queued
            self.shownSinceRestart = shownSinceRestart
            self.idleAtEnd = idleAtEnd
            self.restartTarget = restartTarget
            self.decodedThrough = decodedThrough
        }
    }

    /// - playing: the clock runs. AVPlayer steps its clock back 30–60 ms
    ///   whenever it (re)starts the sound: on play, on a rate change, and
    ///   once more ~20 ms after a seek during playback (measured). Paused,
    ///   the exact frame matters, so nothing is tolerated.
    /// - backstepTolerance: how far before the oldest queued frame a jump may
    ///   land while playing without a restart (the current frame is then
    ///   simply held a moment longer).
    public static func decide(target: CMTime, playing: Bool, state: State,
                              frameDuration: Double, backstepTolerance: Double) -> Decision {
        if state.idleAtEnd {
            // The track's last frame is on screen. A jump that lands in or
            // after it (AVPlayer posts one when it reaches the end) changes
            // nothing; anything earlier needs decoding again.
            if state.shownSinceRestart, let through = state.decodedThrough,
               target >= through - CMTime(seconds: frameDuration, preferredTimescale: 90_000) {
                return .carryOn
            }
            return .restart
        }
        if state.shownSinceRestart, !state.idleAtEnd, let queued = state.queued {
            let back = CMTime(seconds: playing ? backstepTolerance : 0, preferredTimescale: 90_000)
            let slack = CMTime(seconds: frameDuration, preferredTimescale: 90_000)
            return target >= queued.start - back && target <= queued.end + slack ? .carryOn : .restart
        }
        if !state.shownSinceRestart, let aim = state.restartTarget,
           abs((target - aim).seconds) <= backstepTolerance,
           state.decodedThrough.map({ $0 <= target }) ?? true {
            return .retarget
        }
        return .restart
    }
}
#endif
