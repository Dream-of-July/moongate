import Foundation
import MoongateRemoteCore
import Observation

/// Where each video was left, per library item, with the Mac's rules.
@MainActor
@Observable
final class PositionStore {
    private let key: String
    private let defaults: UserDefaults
    private(set) var positions: [String: ResumePosition] = [:]
    private(set) var watched: Set<String> = []
    /// The saved seconds when a card was hidden; the actual position still resumes.
    private var dismissedAt: [String: Double] = [:]

    /// Only explicit library edits revoke a session's current position writes.
    /// These tokens are process-local, never part of the stored history format.
    struct PlaybackGeneration: Equatable {
        let itemID: String
        let storeLifetime: UUID
        fileprivate let edit: UUID?
    }

    @ObservationIgnored private var historyLifetime = UUID()
    @ObservationIgnored private var historyEdits: [String: UUID] = [:]

    init(key: String = "positions.v1", defaults: UserDefaults = .standard) {
        self.key = key
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            positions = stored.positions
            watched = stored.watched
            dismissedAt = stored.dismissedAt ?? [:]
        }
    }

    private struct Stored: Codable {
        var positions: [String: ResumePosition]
        var watched: Set<String>
        var dismissedAt: [String: Double]? // Older records have no shelf dismissals.
    }

    func position(for itemID: String) -> ResumePosition? { positions[itemID] }

    func isDismissedFromContinueWatching(_ itemID: String) -> Bool { dismissedAt[itemID] != nil }

    func dismissFromContinueWatching(_ itemID: String) {
        guard dismissedAt[itemID] == nil, let position = positions[itemID] else { return }
        dismissedAt[itemID] = position.seconds
        persist()
    }

    /// 0…1 for the card's progress line; nil when never started.
    func fraction(for itemID: String) -> Double? {
        if let p = positions[itemID] { return p.fraction }
        return watched.contains(itemID) ? 1 : nil
    }

    func playbackGeneration(for itemID: String) -> PlaybackGeneration {
        PlaybackGeneration(itemID: itemID, storeLifetime: historyLifetime, edit: historyEdits[itemID])
    }

    func acceptsPlayback(_ generation: PlaybackGeneration) -> Bool {
        generation == playbackGeneration(for: generation.itemID)
    }

    func record(playback generation: PlaybackGeneration, seconds: Double, duration: Double) {
        guard acceptsPlayback(generation) else { return }
        let itemID = generation.itemID
        switch ResumePolicy.onStop(seconds: seconds, duration: duration) {
        case .save:
            if let baseline = dismissedAt[itemID] {
                let sameVideo = positions[itemID].map {
                    ResumePolicy.sameVideo(storedDuration: $0.duration, currentDuration: duration)
                } ?? false
                // Another save at or near the dismissed point (such as opening
                // and closing the player) isn't a new reason to show the card.
                if !sameVideo || abs(seconds - baseline) >= ResumePolicy.minimumSeconds {
                    dismissedAt[itemID] = nil
                }
            }
            positions[itemID] = ResumePosition(seconds: seconds, duration: duration, savedAt: Date())
            // Replaying a finished video and stopping partway makes it
            // unfinished again, so it shows in 继续观看 and 未看 alike.
            watched.remove(itemID)
        case .forget:
            positions[itemID] = nil
            watched.insert(itemID)
            dismissedAt[itemID] = nil
        case .keep:
            return
        }
        persist()
    }

    /// A late end-of-media notification is still a playback write.
    func finishPlayback(_ generation: PlaybackGeneration) {
        guard acceptsPlayback(generation) else { return }
        storeWatched(generation.itemID)
    }

    /// "标为已看" from a card or the detail page.
    func markWatched(_ itemID: String) {
        historyEdits[itemID] = UUID()
        storeWatched(itemID)
    }

    private func storeWatched(_ itemID: String) {
        positions[itemID] = nil
        watched.insert(itemID)
        dismissedAt[itemID] = nil
        persist()
    }

    /// "标为未看" or deleting a local link: back to never started.
    func clear(_ itemID: String) {
        historyEdits[itemID] = UUID()
        positions[itemID] = nil
        watched.remove(itemID)
        dismissedAt[itemID] = nil
        persist()
    }

    func isWatched(_ itemID: String) -> Bool { watched.contains(itemID) }

    func clearAll() {
        historyLifetime = UUID()
        historyEdits.removeAll()
        positions = [:]
        watched = []
        dismissedAt = [:]
        persist()
    }

    private func persist() {
        let stored = Stored(positions: positions, watched: watched, dismissedAt: dismissedAt.isEmpty ? nil : dismissedAt)
        defaults.set(try? JSONEncoder().encode(stored), forKey: key)
    }
}
