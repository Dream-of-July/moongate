import Foundation
import UIKit
import MoongateRemoteCore

/// The last library the Mac sent, so the app opens on something even when
/// the Mac is away.
enum LibraryCache {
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
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? RemoteJSON.decoder.decode(LibrarySnapshot.self, from: data)
    }

    static func save(_ snapshot: LibrarySnapshot) {
        guard let data = try? RemoteJSON.encoder.encode(snapshot) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Where each video was left, per library item, with the Mac's rules.
@MainActor
@Observable
final class PositionStore {
    private static let key = "positions.v1"
    private(set) var positions: [String: ResumePosition] = [:]
    private(set) var watched: Set<String> = []

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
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

    func record(itemID: String, seconds: Double, duration: Double) {
        switch ResumePolicy.onStop(seconds: seconds, duration: duration) {
        case .save:
            positions[itemID] = ResumePosition(seconds: seconds, duration: duration, savedAt: Date())
        case .forget:
            positions[itemID] = nil
            watched.insert(itemID)
        case .keep:
            return
        }
        persist()
    }

    /// "标为已看" from a card or the detail page.
    func markWatched(_ itemID: String) {
        positions[itemID] = nil
        watched.insert(itemID)
        persist()
    }

    /// "标为未看", and "从继续观看中移除": back to never started.
    func clear(_ itemID: String) {
        positions[itemID] = nil
        watched.remove(itemID)
        persist()
    }

    func isWatched(_ itemID: String) -> Bool { watched.contains(itemID) }

    func clearAll() {
        positions = [:]
        watched = []
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(Stored(positions: positions, watched: watched)), forKey: Self.key)
    }
}

/// Covers in memory and on disk, fetched once each.
@MainActor
final class CoverStore {
    private let memory = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    var fetch: ((String, Int) async throws -> Data)?

    private var directory: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init() {
        memory.countLimit = 120
    }

    /// Widths come in three sizes so one fetch serves many cards.
    static func bucket(points: CGFloat, scale: CGFloat) -> Int {
        let pixels = Int(points * scale)
        return pixels <= 640 ? 640 : (pixels <= 1280 ? 1280 : 1920)
    }

    func cached(_ item: RemoteItem, width: Int) -> UIImage? {
        guard let rev = item.coverRevision else { return nil }
        return memory.object(forKey: "\(item.id)-\(rev)-\(width)" as NSString)
    }

    func image(for item: RemoteItem, width: Int) async -> UIImage? {
        guard let rev = item.coverRevision else { return nil }
        let key = "\(item.id)-\(rev)-\(width)"
        if let img = memory.object(forKey: key as NSString) { return img }
        if let task = inFlight[key] { return await task.value }
        let file = directory.appendingPathComponent(key + ".jpg")
        let fetch = self.fetch
        let task = Task<UIImage?, Never> {
            if let data = try? Data(contentsOf: file), let img = await Self.decode(data) { return img }
            guard let fetch, let data = try? await fetch(item.id, width), let img = await Self.decode(data) else { return nil }
            try? data.write(to: file, options: .atomic)
            return img
        }
        inFlight[key] = task
        let img = await task.value
        inFlight[key] = nil
        if let img { memory.setObject(img, forKey: key as NSString) }
        return img
    }

    func clearAll() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Decoded off the main thread so scrolling stays smooth.
    nonisolated private static func decode(_ data: Data) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            UIImage(data: data)?.preparingForDisplay()
        }.value
    }
}
