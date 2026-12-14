import Foundation

/// Which file the phone plays. Pure, so every case is tested without a player.
public enum PlaybackChoice: Equatable, Sendable {
    /// `softSubtitles` is false for a burned copy: drawing them again would
    /// show the lines twice.
    case play(RemoteFile, softSubtitles: Bool)
    case unplayable(Unplayable)

    public enum Unplayable: Equatable, Sendable {
        case noVideo
        /// Every file is in this codec and the device has no decoder for it.
        case codec(VideoCodec)
        /// Every file is in a container AVFoundation does not open, e.g. mkv.
        case container(String)
    }

    /// Containers AVPlayer opens.
    public static let playableContainers: Set<String> = ["mp4", "m4v", "mov"]

    /// The clean original when this device decodes it, so playback never
    /// waits for the Mac's conversion; then the Mac's playback copy; then a
    /// burned copy. With `preferBurned` the burned copy goes first (for when
    /// the person wants the look of the burned subtitles).
    public static func choose(files: [RemoteFile], decoders: Set<VideoCodec>, preferBurned: Bool = false) -> PlaybackChoice {
        guard !files.isEmpty else { return .unplayable(.noVideo) }
        let order: [RemoteFile.Role] = preferBurned ? [.burned, .original, .playbackCopy] : [.original, .playbackCopy, .burned]
        let ranked = files.sorted { a, b in
            (order.firstIndex(of: a.role) ?? order.count) < (order.firstIndex(of: b.role) ?? order.count)
        }
        if let file = ranked.first(where: { canPlay($0, decoders: decoders) }) {
            return .play(file, softSubtitles: file.role != .burned)
        }
        if let blocked = ranked.first(where: { playableContainers.contains($0.container) }), let codec = blocked.video?.codec {
            return .unplayable(.codec(codec))
        }
        return .unplayable(.container(ranked[0].container))
    }

    /// A file of unknown codec is tried: AVFoundation decides.
    public static func canPlay(_ file: RemoteFile, decoders: Set<VideoCodec>) -> Bool {
        guard playableContainers.contains(file.container) else { return false }
        guard let codec = file.video?.codec else { return true }
        return decoders.contains(codec)
    }
}

public enum SubtitleMode: String, Codable, Sendable, CaseIterable {
    case bilingual, original, translation, off

    /// Modes that show something with these subtitles.
    public static func available(for subtitles: RemoteSubtitles?) -> [SubtitleMode] {
        guard let subtitles, !subtitles.cues.isEmpty else { return [.off] }
        let translated = subtitles.cues.contains { ($0.translation ?? "").isEmpty == false }
        return translated ? [.bilingual, .original, .translation, .off] : [.original, .off]
    }

    /// The mode to use when the stored one is not available here.
    public func resolved(for subtitles: RemoteSubtitles?) -> SubtitleMode {
        let modes = Self.available(for: subtitles)
        if modes.contains(self) { return self }
        if self == .off { return .off }
        return modes.first ?? .off
    }

    /// Lines to draw for one cue, top to bottom, the way the Mac lays them
    /// out: the translation above, the original under it, smaller.
    public func lines(for cue: RemoteCue) -> [SubtitleLine] {
        let translation = cue.translation.flatMap { $0.isEmpty ? nil : $0 }
        switch self {
        case .off: return []
        case .original: return [SubtitleLine(role: .main, text: cue.original)]
        case .translation: return [SubtitleLine(role: .main, text: translation ?? cue.original)]
        case .bilingual:
            guard let translation, translation != cue.original else { return [SubtitleLine(role: .main, text: cue.original)] }
            return [SubtitleLine(role: .main, text: translation), SubtitleLine(role: .secondary, text: cue.original)]
        }
    }
}

public struct SubtitleLine: Equatable, Hashable, Sendable {
    public enum Role: Sendable {
        /// Full size and opacity.
        case main
        /// The original under a translation: 80 % of the size, 80 % opaque.
        case secondary
    }

    public var role: Role
    public var text: String

    public init(role: Role, text: String) {
        self.role = role
        self.text = text
    }

    /// Font size as a share of the picture height: 13/288 at 16:9, as on the Mac.
    public static func fontSize(role: Role, pictureHeight: Double) -> Double {
        let main = pictureHeight * 13 / 288
        return role == .main ? main : main * 0.8
    }

    /// Outline width: 1/288 of the picture height.
    public static func outlineWidth(pictureHeight: Double) -> Double {
        max(1, pictureHeight / 288)
    }
}

extension RemoteSubtitles {
    /// The cue on screen at `time`, by binary search over the sorted starts.
    public func cue(at time: Double) -> RemoteCue? {
        guard let i = index(at: time) else { return nil }
        return cues[i]
    }

    public func index(at time: Double) -> Int? {
        var lo = 0, hi = cues.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= time { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        // Overlapping cues: look back a few for one that still covers `time`.
        var i = found
        while i >= 0, found - i < 4 {
            if cues[i].end > time { return i }
            i -= 1
        }
        return nil
    }
}

/// Where a video was left. The same rules as the Mac app's
/// `PlaybackResumePolicy`, so both ends agree on what counts as watched.
public struct ResumePosition: Codable, Equatable, Sendable {
    public var seconds: Double
    public var duration: Double
    public var savedAt: Date

    public init(seconds: Double, duration: Double, savedAt: Date) {
        self.seconds = seconds
        self.duration = duration
        self.savedAt = savedAt
    }

    public var fraction: Double { duration > 0 ? min(max(seconds / duration, 0), 1) : 0 }
}

public enum ResumePolicy {
    public static let minimumSeconds: Double = 10

    /// 5 % of the video, at least 5 s and at most 30 s.
    public static func endWindow(duration: Double) -> Double {
        min(30, max(5, duration * 0.05))
    }

    public static func isFinished(_ seconds: Double, duration: Double) -> Bool {
        duration - seconds <= endWindow(duration: duration)
    }

    public static func sameVideo(storedDuration: Double, currentDuration: Double) -> Bool {
        abs(storedDuration - currentDuration) <= max(2, currentDuration * 0.01)
    }

    public enum Save: Equatable, Sendable {
        case save, forget, keep
    }

    /// What to do with the stored position when playback stops at `seconds`.
    public static func onStop(seconds: Double, duration: Double) -> Save {
        guard duration > 0, seconds.isFinite else { return .keep }
        if isFinished(seconds, duration: duration) { return .forget }
        if seconds < minimumSeconds { return .keep }
        return .save
    }

    /// Where to start: the stored position when it belongs to this file.
    public static func startTime(stored: ResumePosition?, duration: Double) -> Double? {
        guard let stored, duration > 0, sameVideo(storedDuration: stored.duration, currentDuration: duration) else { return nil }
        guard stored.seconds >= minimumSeconds, !isFinished(stored.seconds, duration: duration) else { return nil }
        return stored.seconds
    }
}
