import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import MoongateRemoteCore
import UniformTypeIdentifiers
import Vision

/// A folder of Moongate outputs served as a library, read-only. Stands in for
/// the app's library until the host moves into the app.
public final class FolderSource: RemoteHostSource, @unchecked Sendable {
    public let root: URL
    public let hostName: String
    public let hostVersion = "dev"
    public let capabilities: Set<HostCapability> = [.library, .subtitles, .covers, .events]

    private let cacheDir: URL
    private let lock = NSLock()
    private var snapshot = LibrarySnapshot(revision: "", items: [])
    private var files: [String: ServedFile] = [:]
    private var itemFiles: [String: [URL]] = [:]
    private var sidecars: [String: [(URL, FolderNaming.Sidecar)]] = [:]
    private var probes: [String: Probe] = [:]
    private var subscribers: [UUID: AsyncStream<RemoteEvent>.Continuation] = [:]
    private var watcher: Task<Void, Never>?

    struct Probe {
        var stamp: String
        var video: VideoTrackInfo?
        var duration: Double?
    }

    public init(root: URL, hostName: String, cacheDir: URL) {
        self.root = root.standardizedFileURL
        self.hostName = hostName
        self.cacheDir = cacheDir
    }

    /// Rescans every `interval` seconds and tells subscribers when anything
    /// changed.
    public func startWatching(interval: Double = 15) {
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self else { return }
                let before = self.currentRevision
                _ = await self.rescan()
                let after = self.currentRevision
                if after != before { self.broadcast(.library(revision: after)) }
            }
        }
    }

    private var currentRevision: String {
        lock.withLock { snapshot.revision }
    }

    // MARK: RemoteHostSource

    public func librarySnapshot() async throws -> LibrarySnapshot {
        await rescan()
    }

    public func file(id: String) async throws -> ServedFile {
        guard let f = lock.withLock({ files[id] }) else { throw RemoteFailure(.notFound, "找不到这个视频，可能已被移动或删除") }
        return f
    }

    public func subtitles(itemID: String) async throws -> RemoteSubtitles {
        let candidates = lock.withLock { sidecars[itemID] ?? [] }
        if let (url, sidecar) = candidates.first(where: { $0.1.kind == .subtitleDocument }),
           let subs = Self.readDocument(url, sidecar: sidecar) {
            return subs
        }
        // No aligned document: the speech-language SRT as original only.
        let srts = candidates.filter { $0.1.kind == .srt }
        if let (url, sidecar) = srts.first(where: { $0.1.targetLanguage == nil }) ?? srts.first,
           let text = try? String(contentsOf: url, encoding: .utf8) {
            let cues = SRT.parse(text).map { RemoteCue(start: $0.start, end: $0.end, original: $0.text) }
            return RemoteSubtitles(originalLanguage: sidecar.originalLanguage, targetLanguage: nil, cues: cues)
        }
        throw RemoteFailure(.notFound, "这个视频没有字幕")
    }

    public func cover(itemID: String, maxPixelWidth: Int) async throws -> Data {
        let (videos, item) = lock.withLock { (itemFiles[itemID] ?? [], snapshot.items.first { $0.id == itemID }) }
        guard let item, let revision = item.coverRevision else { throw RemoteFailure(.notFound, "没有封面") }
        let width = maxPixelWidth <= 640 ? 640 : (maxPixelWidth <= 1280 ? 1280 : 1920)
        let cached = cacheDir.appendingPathComponent("covers/\(itemID)-\(revision)-\(width)-pick2.jpg")
        if let data = try? Data(contentsOf: cached) { return data }
        for url in videos {
            if let data = await Self.frame(of: url, width: width, duration: item.duration) {
                try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: cached, options: .atomic)
                return data
            }
        }
        throw RemoteFailure(.notFound, "这个视频取不到画面")
    }

    public func events() -> AsyncStream<RemoteEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.withLock { subscribers[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                _ = self.lock.withLock { self.subscribers.removeValue(forKey: id) }
            }
            // An empty task list: this host runs no tasks.
            continuation.yield(.tasks([]))
        }
    }

    private func broadcast(_ event: RemoteEvent) {
        let list = lock.withLock { Array(subscribers.values) }
        for c in list { c.yield(event) }
    }

    // MARK: Scanning

    @discardableResult
    public func rescan() async -> LibrarySnapshot {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        let byDir = Self.filesByDirectory(under: root, keys: keys)

        var items: [RemoteItem] = []
        var newFiles: [String: ServedFile] = [:]
        var newItemFiles: [String: [URL]] = [:]
        var newSidecars: [String: [(URL, FolderNaming.Sidecar)]] = [:]

        for (dir, urls) in byDir {
            var groups: [String: [(URL, RemoteFile.Role)]] = [:]
            for url in urls {
                if let v = FolderNaming.video(url.lastPathComponent) { groups[v.base, default: []].append((url, v.role)) }
            }
            for (base, videos) in groups {
                let itemID = Self.hash(relative(dir) + "/" + base)
                var remoteFiles: [RemoteFile] = []
                var duration: Double?
                var added = Date.distantFuture, updated = Date.distantPast
                var coverStamp = ""
                // Clean original first, so the cover and duration come from it.
                for (url, role) in videos.sorted(by: { ($0.1 == .original ? 0 : 1) < ($1.1 == .original ? 0 : 1) }) {
                    let values = try? url.resourceValues(forKeys: Set(keys))
                    let size = Int64(values?.fileSize ?? 0)
                    let modified = values?.contentModificationDate ?? .distantPast
                    added = min(added, values?.creationDate ?? modified)
                    updated = max(updated, modified)
                    let probe = await probe(url, stamp: "\(size)-\(modified.timeIntervalSince1970)")
                    duration = duration ?? probe.duration
                    if coverStamp.isEmpty, probe.video != nil { coverStamp = probe.stamp }
                    let fileID = Self.hash(relative(url))
                    newFiles[fileID] = ServedFile(url: url, size: size)
                    remoteFiles.append(RemoteFile(
                        id: fileID, name: url.lastPathComponent, role: role, size: size,
                        container: url.pathExtension.lowercased(), video: probe.video
                    ))
                }
                let found = urls.compactMap { u in FolderNaming.sidecar(u.lastPathComponent, base: base).map { (u, $0) } }
                var tracks: [RemoteSubtitleTrack] = []
                for (_, s) in found where s.kind == .subtitleDocument {
                    tracks.append(RemoteSubtitleTrack(originalLanguage: s.originalLanguage, targetLanguage: s.targetLanguage))
                }
                if tracks.isEmpty, let srt = found.first(where: { $0.1.kind == .srt && $0.1.targetLanguage == nil }) {
                    tracks.append(RemoteSubtitleTrack(originalLanguage: srt.1.originalLanguage, targetLanguage: nil))
                }
                let (title, site) = FolderNaming.titleAndSite(base)
                items.append(RemoteItem(
                    id: itemID, title: title, site: site,
                    addedAt: added == .distantFuture ? updated : added, updatedAt: updated,
                    duration: duration, files: remoteFiles, subtitleTracks: tracks,
                    hasScreenText: found.contains { $0.1.kind == .screenText },
                    coverRevision: coverStamp.isEmpty ? nil : Self.hash(coverStamp)
                ))
                // Videos in cover order: clean original, then the rest.
                newItemFiles[itemID] = remoteFiles.compactMap { f in newFiles[f.id]?.url }
                newSidecars[itemID] = found
            }
        }
        items.sort { $0.addedAt > $1.addedAt }
        let revision = Self.hash(items.map { "\($0.id)|\($0.updatedAt.timeIntervalSince1970)|\($0.files.count)|\($0.subtitleTracks.count)" }.joined(separator: ";"))
        let snap = LibrarySnapshot(revision: revision, items: items)
        lock.withLock {
            snapshot = snap
            files = newFiles
            itemFiles = newItemFiles
            sidecars = newSidecars
        }
        return snap
    }

    /// Every regular file under `root` grouped by folder, skipping hidden
    /// files and the reprocessing workspaces.
    static func filesByDirectory(under root: URL, keys: [URLResourceKey]) -> [URL: [URL]] {
        var byDir: [URL: [URL]] = [:]
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            return byDir
        }
        while let url = e.nextObject() as? URL {
            if url.lastPathComponent == ".moongate-versions" { e.skipDescendants(); continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            byDir[url.deletingLastPathComponent(), default: []].append(url)
        }
        return byDir
    }

    private func relative(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return path.hasPrefix(root.path) ? String(path.dropFirst(root.path.count)) : path
    }

    private func probe(_ url: URL, stamp: String) async -> Probe {
        if let p = lock.withLock({ probes[url.path] }), p.stamp == stamp { return p }
        var probe = Probe(stamp: stamp, video: nil, duration: nil)
        let asset = AVURLAsset(url: url)
        if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first {
            let size = (try? await track.load(.naturalSize)) ?? .zero
            let descriptions = (try? await track.load(.formatDescriptions)) ?? []
            let fourCC = descriptions.first.map { Self.fourCC(CMFormatDescriptionGetMediaSubType($0)) } ?? ""
            probe.video = VideoTrackInfo(codec: VideoCodec(fourCC: fourCC), width: Int(abs(size.width)), height: Int(abs(size.height)))
        }
        if let d = try? await asset.load(.duration), d.isNumeric { probe.duration = d.seconds }
        lock.withLock { probes[url.path] = probe }
        return probe
    }

    static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [UInt8(code >> 24 & 0xff), UInt8(code >> 16 & 0xff), UInt8(code >> 8 & 0xff), UInt8(code & 0xff)]
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A frame at 10 % of the video, at most 30 s in, as JPEG.
    static func frame(of url: URL, width: Int, duration: Double?) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width, height: width)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        guard let image = await FramePick.best(from: generator, duration: duration) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Subtitle documents

    /// Only the fields the phone needs from `SubtitleDocument` schema 1.
    struct Document: Decodable {
        struct Cue: Decodable {
            struct Revision: Decodable {
                var original: String?
                var translation: String?
            }

            var start: Double
            var end: Double
            var original: String
            var translation: String?
            var revision: Revision?
        }

        var schemaVersion: Int
        var targetLanguage: String?
        var cues: [Cue]
    }

    static func readDocument(_ url: URL, sidecar: FolderNaming.Sidecar) -> RemoteSubtitles? {
        guard let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(Document.self, from: data),
              doc.schemaVersion == 1 else { return nil }
        let cues = doc.cues.map {
            RemoteCue(
                start: $0.start, end: $0.end,
                original: $0.revision?.original ?? $0.original,
                translation: $0.revision?.translation ?? $0.translation
            )
        }
        return RemoteSubtitles(originalLanguage: sidecar.originalLanguage, targetLanguage: doc.targetLanguage ?? sidecar.targetLanguage, cues: cues)
    }
}

enum SRT {
    struct Cue {
        var start: Double
        var end: Double
        var text: String
    }

    static func parse(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timing].components(separatedBy: "-->")
            guard parts.count == 2, let s = time(parts[0]), let e = time(parts[1]) else { continue }
            let body = lines[(timing + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { cues.append(Cue(start: s, end: e, text: body)) }
        }
        return cues
    }

    static func time(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let p = t.split(separator: ":")
        guard p.count == 3, let h = Double(p[0]), let m = Double(p[1]), let sec = Double(p[2]) else { return nil }
        return h * 3600 + m * 60 + sec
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
