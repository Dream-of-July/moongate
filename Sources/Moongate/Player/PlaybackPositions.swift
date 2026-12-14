import Combine
import Foundation

/// Where a video was left, kept per library item so the clean original, the
/// burned copy and a reprocessed version share one timeline.
struct PlaybackPosition: Codable, Equatable {
    var seconds: Double
    /// The length of the file it was saved from; a file of another length is
    /// another video, and the position is dropped.
    var duration: Double
    var savedAt: Date
    /// The file last opened for it did not say how long it was, so it
    /// started at the beginning: the menus do not promise to resume it.
    var lengthWasUnknown = false

    /// How much of the video was watched, from 0 to 1.
    var fraction: Double { duration > 0 ? min(max(seconds / duration, 0), 1) : 0 }

    enum CodingKeys: String, CodingKey {
        case seconds, duration, savedAt, lengthWasUnknown
    }
}

extension PlaybackPosition {
    /// A position saved before `lengthWasUnknown` existed reads as known.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seconds = try container.decode(Double.self, forKey: .seconds)
        duration = try container.decode(Double.self, forKey: .duration)
        savedAt = try container.decode(Date.self, forKey: .savedAt)
        lengthWasUnknown = try container.decodeIfPresent(Bool.self, forKey: .lengthWasUnknown) ?? false
    }

    /// The flag is written only when set: an entry stays ids and numbers.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(seconds, forKey: .seconds)
        try container.encode(duration, forKey: .duration)
        try container.encode(savedAt, forKey: .savedAt)
        if lengthWasUnknown { try container.encode(true, forKey: .lengthWasUnknown) }
    }
}

/// The rules for remembering and resuming a position. Pure, so every
/// threshold is tested without a player.
enum PlaybackResumePolicy {
    /// Nothing before this is worth coming back to.
    static let minimumSeconds: Double = 10

    /// The stretch at the end that counts as having watched the video: 5 %
    /// of it, at least 5 s and at most 30 s (6 s of a two-minute song, 30 s
    /// of anything past ten minutes).
    static func endWindow(duration: Double) -> Double {
        min(30, max(5, duration * 0.05))
    }

    static func isFinished(_ seconds: Double, duration: Double) -> Bool {
        duration - seconds <= endWindow(duration: duration)
    }

    /// Two lengths belong to the same video when they differ by at most 2 s
    /// or 1 %, whichever is more.
    static func sameVideo(storedDuration: Double, currentDuration: Double) -> Bool {
        abs(storedDuration - currentDuration) <= max(2, currentDuration * 0.01)
    }

    enum Save: Equatable {
        /// Remember this position.
        case save
        /// Forget the video's position: next time it starts at the beginning.
        case clear
    }

    /// What to do with the position the video is at now. Nil when the length
    /// is not known yet: nothing is changed then.
    static func save(_ seconds: Double, duration: Double?) -> Save? {
        guard let duration, duration > 0, seconds.isFinite else { return nil }
        if seconds < minimumSeconds || isFinished(seconds, duration: duration) { return .clear }
        return .save
    }

    enum Resume: Equatable {
        /// Start here.
        case resume(Double)
        /// The position is for another file or is not worth resuming: forget it.
        case discard
        /// The length is unknown: start at the beginning, but keep the
        /// position for a later try.
        case keep
    }

    static func resume(_ position: PlaybackPosition, duration: Double?) -> Resume {
        guard let duration, duration > 0, duration.isFinite else { return .keep }
        guard sameVideo(storedDuration: position.duration, currentDuration: duration) else { return .discard }
        guard save(position.seconds, duration: duration) == .save else { return .discard }
        return .resume(position.seconds)
    }
}

/// The positions of this Mac's videos, in one UserDefaults entry. Only item
/// ids and numbers are kept: no titles, no paths.
@MainActor
final class PlaybackPositionStore: ObservableObject {
    static let shared = PlaybackPositionStore()

    static let key = "player.positions"
    /// The oldest positions go first beyond this.
    static let capacity = 300

    /// Changes when a position is committed (paused, left, finished or
    /// cleared), not on the periodic saves while a video plays, so the covers
    /// are redrawn only then.
    @Published private(set) var revision = 0

    private let defaults: UserDefaults
    private let now: () -> Date
    private var positions: [String: PlaybackPosition]

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        positions = defaults.data(forKey: Self.key).map(Self.decode) ?? [:]
    }

    /// Reads each entry on its own: anything unreadable is forgotten rather
    /// than failing playback, and one bad entry does not take the rest.
    static func decode(_ data: Data) -> [String: PlaybackPosition] {
        guard let entries = try? JSONDecoder().decode([String: Lenient].self, from: data) else { return [:] }
        return entries.reduce(into: [:]) { result, entry in
            guard UUID(uuidString: entry.key) != nil, let position = entry.value.position,
                  position.seconds.isFinite, position.duration.isFinite, position.duration > 0 else { return }
            result[entry.key] = position
        }
    }

    /// One entry, or nil when it cannot be read.
    private struct Lenient: Decodable {
        let position: PlaybackPosition?

        init(from decoder: Decoder) throws {
            position = try? PlaybackPosition(from: decoder)
        }
    }

    func position(for itemID: UUID) -> PlaybackPosition? {
        positions[itemID.uuidString]
    }

    /// Whether opening the video would really go back to its place, so a
    /// menu may say 继续播放.
    func resumes(_ itemID: UUID) -> Bool {
        guard let position = position(for: itemID), !position.lengthWasUnknown else { return false }
        if case .resume = PlaybackResumePolicy.resume(position, duration: position.duration) { return true }
        return false
    }

    /// The file opened for this video did not say how long it was: it
    /// started at the beginning, and its place is kept for a later try.
    func markLengthUnknown(_ itemID: UUID) {
        let key = itemID.uuidString
        guard var position = positions[key], !position.lengthWasUnknown else { return }
        position.lengthWasUnknown = true
        positions[key] = position
        write()
        revision += 1
    }

    var count: Int { positions.count }

    /// Applies the policy to where the video is now: remembers it, or forgets
    /// the video's position near its start or end. `commits`: the person
    /// paused, left or finished, and the covers should show it.
    func record(_ seconds: Double, duration: Double?, for itemID: UUID, commits: Bool) {
        switch PlaybackResumePolicy.save(seconds, duration: duration) {
        case .save?:
            guard let duration else { return }
            positions[itemID.uuidString] = PlaybackPosition(seconds: seconds, duration: duration, savedAt: now())
            evictOldest()
            write()
            if commits { revision += 1 }
        case .clear?:
            remove(itemID)
        case nil:
            return
        }
    }

    /// Forgets a video's position: it starts at the beginning next time.
    func remove(_ itemID: UUID) {
        guard positions.removeValue(forKey: itemID.uuidString) != nil else { return }
        write()
        revision += 1
    }

    private func evictOldest() {
        let excess = positions.count - Self.capacity
        guard excess > 0 else { return }
        let oldest = positions.sorted { $0.value.savedAt < $1.value.savedAt }.prefix(excess)
        for (key, _) in oldest { positions.removeValue(forKey: key) }
    }

    private func write() {
        guard let data = try? JSONEncoder().encode(positions) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
