import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import MoongateRemoteCore
import UniformTypeIdentifiers
import Vision

/// Reads what the phone needs to know about a video (codec, size, length) and
/// grabs cover frames, off the main actor. Results are kept by file path and
/// stamp (size and date), in memory and in the host's cache folder, so a
/// library is probed once, not on every snapshot. At most a few files are
/// opened at a time.
///
/// Lifted from the development host's folder source (`FolderSource`).
public actor MediaProbe {
    public struct Result: Codable, Sendable, Equatable {
        public var stamp: String
        public var video: VideoTrackInfo?
        public var duration: Double?

        public init(stamp: String, video: VideoTrackInfo? = nil, duration: Double? = nil) {
            self.stamp = stamp
            self.video = video
            self.duration = duration
        }
    }

    private let directory: URL?
    private let concurrency: Int
    private var results: [String: Result] = [:]
    private var loaded = false
    private var unsaved = false
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// `directory` nil: memory only (tests).
    public init(directory: URL?, concurrency: Int = 3) {
        self.directory = directory
        self.concurrency = max(concurrency, 1)
    }

    /// The host's cache folder, beside the app's own caches.
    public static func defaultDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Moongate", isDirectory: true)
            .appendingPathComponent("RemoteHost", isDirectory: true)
    }

    // MARK: Probing

    public func probe(_ url: URL, stamp: String) async -> Result {
        loadIfNeeded()
        if let known = results[url.path], known.stamp == stamp { return known }
        await acquire()
        defer { release() }
        if let known = results[url.path], known.stamp == stamp { return known }
        let result = await Self.read(url, stamp: stamp)
        results[url.path] = result
        unsaved = true
        return result
    }

    /// Writes what was probed since the last save. With `keeping`, results
    /// for other files (deleted, replaced, moved) are dropped first, so the
    /// file does not grow for ever.
    public func save(keeping paths: Set<String>? = nil) {
        if let paths {
            loadIfNeeded()
            let before = results.count
            results = results.filter { paths.contains($0.key) }
            if results.count != before { unsaved = true }
        }
        guard unsaved, let directory else { return }
        unsaved = false
        guard let data = try? JSONEncoder().encode(results) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent(Self.probeFile), options: .atomic)
    }

    private static let probeFile = "probes.json"

    /// The files results are kept for (tests).
    var knownPaths: Set<String> { Set(results.keys) }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let directory,
              let data = try? Data(contentsOf: directory.appendingPathComponent(Self.probeFile)),
              let stored = try? JSONDecoder().decode([String: Result].self, from: data) else { return }
        results = stored
    }

    private static func read(_ url: URL, stamp: String) async -> Result {
        var result = Result(stamp: stamp)
        let asset = AVURLAsset(url: url)
        if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first {
            let size = (try? await track.load(.naturalSize)) ?? .zero
            let descriptions = (try? await track.load(.formatDescriptions)) ?? []
            let fourCC = descriptions.first.map { fourCCString(CMFormatDescriptionGetMediaSubType($0)) } ?? ""
            result.video = VideoTrackInfo(codec: VideoCodec(fourCC: fourCC), width: Int(abs(size.width)), height: Int(abs(size.height)))
        }
        if let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0 {
            result.duration = duration.seconds
        }
        return result
    }

    static func fourCCString(_ code: FourCharCode) -> String {
        let bytes = [UInt8(code >> 24 & 0xff), UInt8(code >> 16 & 0xff), UInt8(code >> 8 & 0xff), UInt8(code & 0xff)]
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: Cover frames

    /// The widths frames are made at; a request gets the next one up.
    public static func frameWidth(for requested: Int) -> Int {
        requested <= 640 ? 640 : (requested <= 1280 ? 1280 : 1920)
    }

    /// A JPEG frame at 10 % of the video (at most 30 s in), cached on disk.
    public func frame(of url: URL, stamp: String, width: Int, duration: Double?) async -> Data? {
        let width = Self.frameWidth(for: width)
        let cached = directory.map { frameURL(in: $0, for: url, stamp: stamp, width: width) }
        if let cached, let data = try? Data(contentsOf: cached), !data.isEmpty { return data }
        await acquire()
        defer { release() }
        guard let data = await Self.grabFrame(of: url, width: width, duration: duration) else { return nil }
        if let cached {
            try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cached, options: .atomic)
            trimFrames(in: cached.deletingLastPathComponent())
        }
        return data
    }

    private func frameURL(in directory: URL, for url: URL, stamp: String, width: Int) -> URL {
        let key = SHA256.hash(data: Data("\(url.path)\u{0}\(stamp)\u{0}pick2".utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("covers", isDirectory: true).appendingPathComponent("\(key)-\(width).jpg")
    }

    /// Keeps the folder to the most recent frames.
    private func trimFrames(in folder: URL, keeping limit: Int = 600) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys),
              files.count > limit else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast) }
        for (file, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - limit) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Make a smaller phone copy. Never rewrite the Mac sidecar.
    static func summaryThumbnail(_ data: Data, width: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: width
              ] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    static func grabFrame(of url: URL, width: Int, duration: Double?) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width, height: width)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        guard let image = await FramePick.best(from: generator, duration: duration) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    // MARK: Limiting

    private func acquire() async {
        if running < concurrency {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            // The slot passes straight to the next one waiting.
            waiting.removeFirst().resume()
        }
    }
}

/// Picks the frame the phone shows for a video: not a title card, not a
/// black cut. A few moments are tried; the one with the least writing on it
/// (above the bottom quarter, where subtitles sit) and enough light wins,
/// and a clean one ends the search early.
enum FramePick {
    /// Seconds to try, in order: early, but past an intro.
    static func moments(duration: Double?) -> [Double] {
        guard let duration, duration > 0 else { return [3, 30] }
        let wanted = [min(duration * 0.1, 30), duration * 0.25, duration * 0.4, duration * 0.55]
        return wanted.filter { $0 < duration - 1 }.isEmpty ? [duration / 2] : wanted.filter { $0 < duration - 1 }
    }

    static func best(from generator: AVAssetImageGenerator, duration: Double?) async -> CGImage? {
        var best: (image: CGImage, score: Double)?
        for at in moments(duration: duration) {
            guard let image = try? await generator.image(at: CMTime(seconds: at, preferredTimescale: 600)).image else { continue }
            let score = score(image)
            if best.map({ score < $0.score }) ?? true { best = (image, score) }
            if score < 0.005 { break }
        }
        return best?.image
    }

    /// Lower is better: the share of the frame covered by writing, plus one
    /// when the frame is nearly black.
    static func score(_ image: CGImage) -> Double {
        let request = VNDetectTextRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([request])
        // Vision counts up from the bottom.
        let writing = (request.results ?? [])
            .map(\.boundingBox)
            .filter { $0.midY > 0.25 }
            .reduce(0) { $0 + Double($1.width * $1.height) }
        return writing + (brightness(image) < 0.12 ? 1 : 0)
    }

    /// The frame's average brightness, 0 black to 1 white.
    static func brightness(_ image: CGImage) -> Double {
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        guard let context = CGContext(
            data: &pixels, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 1 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        var total = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            total += 0.2126 * Double(pixels[i]) + 0.7152 * Double(pixels[i + 1]) + 0.0722 * Double(pixels[i + 2])
        }
        return total / (64 * 255)
    }
}
