import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What one cover view asks for: the remote picture the library knows, and
/// the downloaded video to take a frame from when there is no picture or it
/// cannot be fetched.
struct ThumbnailCoverRequest: Hashable, Sendable {
    let remoteURL: URL?
    let videoFileURL: URL?

    /// Key of the decoded image in the in-memory cache, or nil when there is
    /// nothing to load. A frame that stands in for a failed remote picture is
    /// kept under the remote URL, so the fallback is not retried on every
    /// appearance.
    var memoryKey: URL? { remoteURL ?? videoFileURL }

    /// Whether a load that just finished may be put on screen. Cells are
    /// reused while loads run, so a late result for the previous video must
    /// be dropped rather than shown for a moment.
    static func accepts(completed: Self, current: Self?, isVisible: Bool, isCancelled: Bool) -> Bool {
        !isCancelled && isVisible && completed == current
    }

    /// Whether an image that was loaded for one request may be drawn while
    /// the view shows another. SwiftUI draws a reused view with its new input
    /// before `onChange` runs, so the body checks this as well.
    /// Requests that share a memory entry show the same picture, so a video
    /// file arriving under an existing cover keeps it on screen instead of
    /// blinking to the placeholder while the new request reloads.
    static func shows(loadedFor: Self?, current: Self) -> Bool {
        guard let loadedFor else { return false }
        return loadedFor == current || (loadedFor.memoryKey != nil && loadedFor.memoryKey == current.memoryKey)
    }
}

/// Stable names for cached covers. They depend only on the input, never on
/// the process, so a cover written today is found after the next launch.
enum CoverCacheKey {
    static func remote(_ url: URL) -> String {
        digest("remote\u{0}" + url.absoluteString)
    }

    /// A frame belongs to one version of a file: replacing the video at the
    /// same path changes its modification date and so the key.
    static func videoFrame(fileURL: URL, modifiedAt: Date) -> String {
        let milliseconds = Int64((modifiedAt.timeIntervalSince1970 * 1000).rounded())
        return digest("frame-v1\u{0}\(fileURL.standardizedFileURL.path)\u{0}\(milliseconds)")
    }

    /// A large picture for the home page and a video's page, at one of a few
    /// widths, so a resized window finds the one already made.
    static func heroFrame(fileURL: URL, modifiedAt: Date, pixelWidth: Int) -> String {
        let milliseconds = Int64((modifiedAt.timeIntervalSince1970 * 1000).rounded())
        return digest("hero-v1\u{0}\(fileURL.standardizedFileURL.path)\u{0}\(milliseconds)\u{0}\(pixelWidth)")
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Covers on disk, under the user's Caches folder, so a library opens
/// without asking the network for every picture again.
///
/// Files are written atomically and their modification date records the last
/// use; when the folder grows past its limit the least recently used files go
/// first. An actor keeps reads, writes and eviction in order, off the main
/// thread.
actor CoverDiskCache {
    static let defaultByteLimit = 300 * 1024 * 1024
    static let shared = CoverDiskCache(directory: defaultDirectory())

    static func defaultDirectory() -> URL {
        let fileManager = FileManager.default
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let name = Bundle.main.bundleIdentifier ?? "Moongate"
        return caches
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("Covers", isDirectory: true)
    }

    private static let fileExtension = "jpg"

    let directory: URL
    private let byteLimit: Int
    private let now: @Sendable () -> Date
    private let fileManager = FileManager()
    /// Bytes on disk, counted once and then kept up to date by this actor.
    private var knownByteCount: Int?

    init(directory: URL, byteLimit: Int = defaultByteLimit, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.byteLimit = max(byteLimit, 1)
        self.now = now
    }

    func data(for key: String) -> Data? {
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        markUsed(url)
        return data
    }

    func store(_ data: Data, for key: String) {
        guard !data.isEmpty, data.count <= byteLimit else { return }
        let url = fileURL(for: key)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let replaced = fileSize(of: url)
            try data.write(to: url, options: .atomic)
            markUsed(url)
            if let known = knownByteCount {
                knownByteCount = max(known - replaced + data.count, 0)
            } else {
                knownByteCount = entries().reduce(0) { $0 + $1.size }
            }
        } catch {
            // A cover that cannot be written is fetched again next time.
            return
        }
        if let known = knownByteCount, known > byteLimit {
            evict(keeping: url)
        }
    }

    func contains(_ key: String) -> Bool {
        fileManager.fileExists(atPath: fileURL(for: key).path)
    }

    func byteCount() -> Int {
        if let knownByteCount { return knownByteCount }
        let total = entries().reduce(0) { $0 + $1.size }
        knownByteCount = total
        return total
    }

    // MARK: Files

    private struct Entry {
        let url: URL
        let size: Int
        let lastUsed: Date
    }

    private func fileURL(for key: String) -> URL {
        directory.appendingPathComponent(key).appendingPathExtension(Self.fileExtension)
    }

    private func markUsed(_ url: URL) {
        try? fileManager.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
    }

    private func fileSize(of url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    private func entries() -> [Entry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.compactMap { url in
            guard url.pathExtension == Self.fileExtension,
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { return nil }
            return Entry(
                url: url,
                size: values.fileSize ?? 0,
                lastUsed: values.contentModificationDate ?? .distantPast
            )
        }
    }

    /// Removes the least recently used covers until the folder is a tenth
    /// under its limit, so that the next few writes do not each evict again.
    /// The cover just written stays.
    private func evict(keeping kept: URL) {
        let ordered = entries().sorted {
            $0.lastUsed == $1.lastUsed ? $0.url.lastPathComponent < $1.url.lastPathComponent : $0.lastUsed < $1.lastUsed
        }
        var total = ordered.reduce(0) { $0 + $1.size }
        let target = byteLimit - byteLimit / 10
        for entry in ordered where total > target {
            guard entry.url.standardizedFileURL != kept.standardizedFileURL else { continue }
            if (try? fileManager.removeItem(at: entry.url)) != nil {
                total -= entry.size
            }
        }
        knownByteCount = max(total, 0)
    }
}

/// JPEG is small, quick to decode and enough for a cover.
enum CoverImageCodec {
    static func encode(_ image: CGImage, quality: Double = 0.82) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// A picture for a downloaded video that has none of its own.
enum VideoFrameGenerator {
    /// Large enough for a grid cover on a Retina screen.
    static let maximumSize = CGSize(width: 640, height: 640)
    /// A tenth of the way in usually skips black intros and logos; very long
    /// videos are not searched far.
    static let latestFrameSeconds: Double = 30

    static func frameTime(forDuration seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return min(seconds * 0.1, latestFrameSeconds)
    }

    static func frame(from fileURL: URL, maximumSize: CGSize = maximumSize) async throws -> CGImage {
        let asset = AVURLAsset(url: fileURL)
        let duration = try await asset.load(.duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumSize
        // A nearby keyframe is as good a cover and much quicker to decode.
        let tolerance = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let time = CMTime(seconds: frameTime(forDuration: duration.seconds), preferredTimescale: 600)
        try Task.checkCancellation()
        return try await generator.image(at: time).image
    }
}

/// Lets only a few expensive jobs run at once, so a grid of local videos
/// does not open hundreds of decoders together.
actor CoverWorkLimiter {
    static let frames = CoverWorkLimiter(limit: 2)

    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = max(limit, 1) }

    func run<Value: Sendable>(_ work: @Sendable () async throws -> Value) async throws -> Value {
        await acquire()
        do {
            // A cell that scrolled away while it waited needs nothing.
            try Task.checkCancellation()
            let value = try await work()
            release()
            return value
        } catch {
            release()
            throw error
        }
    }

    private func acquire() async {
        if running < limit {
            running += 1
            return
        }
        // The slot is handed over by `release`, so `running` stays counted.
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty {
            running = max(running - 1, 0)
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// Frame keys whose video could not be read, for this run of the app.
final class FailedFrames: @unchecked Sendable {
    static let shared = FailedFrames()
    private let lock = NSLock()
    private var keys = Set<String>()

    func contains(_ key: String) -> Bool { lock.withLock { keys.contains(key) } }
    func insert(_ key: String) { lock.withLock { _ = keys.insert(key) } }
}
