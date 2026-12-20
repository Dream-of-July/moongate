import Foundation
import UIKit
import MoongateRemoteCore
import Observation

/// The last library the Mac sent, so the app opens on something even when
/// the Mac is away. Writes and removals go through one queue in the order
/// they were asked for: an older snapshot cannot land last, and a removal
/// cannot be undone by a write still on its way.
enum LibraryCache {
    private static let queue = DispatchQueue(label: "com.moongate.companion.library-cache", qos: .utility)

    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var u = dir.appendingPathComponent("library.json")
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
        return u
    }

    static func load() -> LibrarySnapshot? {
        queue.sync {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? RemoteJSON.decoder.decode(LibrarySnapshot.self, from: data)
        }
    }

    static func save(_ snapshot: LibrarySnapshot) {
        queue.async {
            guard let data = try? RemoteJSON.encoder.encode(snapshot) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static func clear() {
        queue.async { try? FileManager.default.removeItem(at: url) }
    }
}

/// Where each video was left, per library item, with the Mac's rules.
@MainActor
@Observable
final class PositionStore {
    private let key: String
    private(set) var positions: [String: ResumePosition] = [:]
    private(set) var watched: Set<String> = []

    /// Only explicit library edits revoke a session's current position writes.
    /// These tokens are process-local, never part of the stored history format.
    struct PlaybackGeneration: Equatable {
        let itemID: String
        let storeLifetime: UUID
        fileprivate let edit: UUID?
    }

    @ObservationIgnored private var historyLifetime = UUID()
    @ObservationIgnored private var historyEdits: [String: UUID] = [:]

    init(key: String = "positions.v1") {
        self.key = key
        if let data = UserDefaults.standard.data(forKey: key),
           let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            positions = stored.positions
            watched = stored.watched
        }
    }

    private struct Stored: Codable {
        var positions: [String: ResumePosition]
        var watched: Set<String>
    }

    func position(for itemID: String) -> ResumePosition? { positions[itemID] }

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
            positions[itemID] = ResumePosition(seconds: seconds, duration: duration, savedAt: Date())
            // Replaying a finished video and stopping partway makes it
            // unfinished again, so it shows in 继续观看 and 未看 alike.
            watched.remove(itemID)
        case .forget:
            positions[itemID] = nil
            watched.insert(itemID)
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
        persist()
    }

    /// "标为未看", and "从继续观看中移除": back to never started.
    func clear(_ itemID: String) {
        historyEdits[itemID] = UUID()
        positions[itemID] = nil
        watched.remove(itemID)
        persist()
    }

    func isWatched(_ itemID: String) -> Bool { watched.contains(itemID) }

    func clearAll() {
        historyLifetime = UUID()
        historyEdits.removeAll()
        positions = [:]
        watched = []
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(Stored(positions: positions, watched: watched)), forKey: key)
    }
}

/// Covers in memory and on disk, fetched once each.
@MainActor
final class CoverStore {
    private let memory = NSCache<NSString, UIImage>()
    /// The last picture shown for each item, whatever its revision or
    /// width, so a failed refetch never blanks a card.
    private let lastShown = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    var fetch: ((String, Int) async throws -> Data)?

    nonisolated private static let widths = [640, 1280, 1920]

    nonisolated private static let directory: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    init() {
        // Limits are in bytes of decoded pixels: a 1920-wide cover is about
        // 8 MB, a card-sized one under 1 MB, so a count would say little.
        memory.totalCostLimit = 96 << 20
        lastShown.totalCostLimit = 32 << 20
    }

    /// Widths come in three sizes so one fetch serves many cards.
    static func bucket(points: CGFloat, scale: CGFloat) -> Int {
        let pixels = Int(points * scale)
        return pixels <= 640 ? 640 : (pixels <= 1280 ? 1280 : 1920)
    }

    nonisolated private static func key(_ item: RemoteItem, _ revision: String, _ width: Int) -> String {
        // Above 640 the Mac sends a frame of the video; since it picks one
        // without a title card, frames kept from before are not reused.
        width > 640 ? "\(item.id)-\(revision)-\(width)-pick2" : "\(item.id)-\(revision)-\(width)"
    }

    nonisolated private static func file(_ key: String) -> URL {
        directory.appendingPathComponent(key + ".jpg")
    }

    /// This size of the cover if it is in memory, and no other.
    func exact(_ item: RemoteItem, width: Int) -> UIImage? {
        guard let rev = item.coverRevision else { return nil }
        return memory.object(forKey: Self.key(item, rev, width) as NSString)
    }

    /// What can be drawn right now without waiting: the exact size, else
    /// another size of the same cover, else the item's previous picture.
    func cached(_ item: RemoteItem, width: Int) -> UIImage? {
        guard let rev = item.coverRevision else { return nil }
        if let exact = memory.object(forKey: Self.key(item, rev, width) as NSString) { return exact }
        for other in Self.widths where other != width {
            if let image = memory.object(forKey: Self.key(item, rev, other) as NSString) { return image }
        }
        return lastShown.object(forKey: item.id as NSString)
    }

    func image(for item: RemoteItem, width: Int) async -> UIImage? {
        guard let rev = item.coverRevision else { return nil }
        let key = Self.key(item, rev, width)
        if let img = memory.object(forKey: key as NSString) { return img }
        if let task = inFlight[key] { return await task.value }
        let fetch = self.fetch
        let id = item.id
        // Detached: reading, decoding and writing stay off the main thread
        // while a shelf scrolls.
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            let file = Self.file(key)
            if let data = try? Data(contentsOf: file), let img = Self.decode(data) { return img }
            guard let fetch, let data = try? await fetch(id, width), let img = Self.decode(data) else { return nil }
            try? data.write(to: file, options: .atomic)
            return img
        }
        inFlight[key] = task
        let img = await task.value
        inFlight[key] = nil
        if let img {
            memory.setObject(img, forKey: key as NSString, cost: Self.cost(img))
            lastShown.setObject(img, forKey: item.id as NSString, cost: Self.cost(img))
            return img
        }
        // The Mac is away or the fetch failed: any size of this cover that
        // is already on the phone, else whatever the card showed before.
        if let other = await otherSize(of: item, revision: rev, than: width) { return other }
        return lastShown.object(forKey: item.id as NSString)
    }

    private func otherSize(of item: RemoteItem, revision: String, than width: Int) async -> UIImage? {
        // Nearest first: larger sizes look right, a smaller one is soft but better than nothing.
        let others = Self.widths.filter { $0 > width } + Self.widths.filter { $0 < width }.reversed()
        for other in others {
            if let image = memory.object(forKey: Self.key(item, revision, other) as NSString) { return image }
        }
        let keys = others.map { Self.key(item, revision, $0) }
        let found = await Task.detached(priority: .userInitiated) { () -> (String, UIImage)? in
            for key in keys {
                if let data = try? Data(contentsOf: Self.file(key)), let img = Self.decode(data) { return (key, img) }
            }
            return nil
        }.value
        guard let (key, image) = found else { return nil }
        memory.setObject(image, forKey: key as NSString, cost: Self.cost(image))
        lastShown.setObject(image, forKey: item.id as NSString, cost: Self.cost(image))
        return image
    }

    func clearAll() {
        memory.removeAllObjects()
        lastShown.removeAllObjects()
        inFlight.values.forEach { $0.cancel() }
        let directory = Self.directory
        Task.detached(priority: .utility) {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            files.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    nonisolated private static func decode(_ data: Data) -> UIImage? {
        UIImage(data: data)?.preparingForDisplay()
    }

    /// Bytes of decoded pixels.
    nonisolated private static func cost(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 1 << 20 }
        return cg.bytesPerRow * cg.height
    }
}
