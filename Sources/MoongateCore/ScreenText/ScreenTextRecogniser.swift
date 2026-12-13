import Foundation
import MoongateMobileCore

/// What was read out of a video's picture, before any rule or AI looked at it.
public struct ScreenTextRecognition: Sendable, Equatable {
    public var tracks: [ScreenTextTrack]
    /// Picture width over height, in display orientation.
    public var aspect: Double
    /// Seconds; 0 when unknown.
    public var duration: Double
    /// Read from the cache: nothing was recognised this time.
    public var cacheHit: Bool

    public init(tracks: [ScreenTextTrack], aspect: Double, duration: Double, cacheHit: Bool = false) {
        self.tracks = tracks
        self.aspect = aspect
        self.duration = duration
        self.cacheHit = cacheHit
    }
}

public enum ScreenTextRecognitionError: Error, LocalizedError, Equatable {
    /// Neither the system nor ffmpeg could give frames of this video.
    case cannotReadFrames(String?)
    /// Text recognition itself failed.
    case recognitionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .cannotReadFrames:
            return CoreL10n.t(L.ScreenText.cannotReadFrames)
        case .recognitionFailed(let reason):
            return reason
        }
    }
}

public enum ScreenTextRecognitionEvent: Sendable, Equatable {
    /// Before the first frame was read: the first reading by an app the system
    /// has not seen before (a new install or build, or after a system update)
    /// waits while the system prepares the recognition model. Measured on an M1
    /// Max: about a minute before the first reading, and the next readings stay
    /// slow for about another minute (a 240 s clip took 138 s instead of 10 s);
    /// longer on a busy Mac.
    case preparing
    /// 0–1 of the video.
    case progress(Double)
}

// MARK: - Cache

/// Raw tracks by video, so processing the same video into another language
/// does not read its picture again. The key is the file's size and
/// modification time (not its path: a copy of the file is the same video),
/// the recogniser version and the language hint.
public struct ScreenTextRecognitionCache: Sendable {
    public static let maximumEntries = 200

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `<caches>/<bundle id>/ScreenText`, beside the cover cache.
    public static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return caches
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Moongate", isDirectory: true)
            .appendingPathComponent("ScreenText", isDirectory: true)
    }

    /// nil when the file cannot be inspected: such a video is never cached.
    public static func key(
        for video: URL,
        sourceLanguage: String?,
        version: Int = ScreenTextRecognitionSettings.recogniserVersion,
        fileManager: FileManager = .default
    ) -> String? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: video.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let milliseconds = Int64((modified.timeIntervalSince1970 * 1000).rounded())
        // Only letters, digits and "-" reach the file name.
        let language = (sourceLanguage ?? "").lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        return "v\(version)-\(size)-\(milliseconds)-\(language.isEmpty ? "auto" : String(language.prefix(16)))"
    }

    func url(forKey key: String) -> URL {
        directory.appendingPathComponent(key + ".json")
    }

    public func load(key: String) -> ScreenTextRecognition? {
        guard let data = try? Data(contentsOf: url(forKey: key)),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.key == key else { return nil }
        return ScreenTextRecognition(
            tracks: stored.tracks.map(\.track), aspect: stored.aspect, duration: stored.duration, cacheHit: true
        )
    }

    public func store(_ recognition: ScreenTextRecognition, key: String, fileManager: FileManager = .default) {
        let stored = Stored(
            key: key,
            aspect: recognition.aspect,
            duration: recognition.duration,
            tracks: recognition.tracks.map(Stored.Track.init)
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url(forKey: key), options: .atomic)
        prune(fileManager: fileManager)
    }

    /// Keeps the most recently written entries.
    private func prune(fileManager: FileManager) {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let entries = files.filter { $0.pathExtension == "json" }
        guard entries.count > Self.maximumEntries else { return }
        let dated = entries.map { url -> (URL, Date) in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(Self.maximumEntries) {
            try? fileManager.removeItem(at: url)
        }
    }

    private struct Stored: Codable {
        struct Sample: Codable {
            var time: Double
            var box: ScreenTextBox
        }

        struct Track: Codable {
            var text: String
            var start: Double
            var end: Double
            var box: ScreenTextBox
            var samples: [Sample]
            var driftCentre: Double
            var driftHeight: Double
            var confidence: Double

            init(_ track: ScreenTextTrack) {
                text = track.text
                start = track.start
                end = track.end
                box = track.box
                samples = track.samples.map { Sample(time: $0.time, box: $0.box) }
                driftCentre = track.drift.centre
                driftHeight = track.drift.heightChange
                confidence = track.meanConfidence
            }

            var track: ScreenTextTrack {
                ScreenTextTrack(
                    text: text,
                    start: start,
                    end: end,
                    box: box,
                    samples: samples.map { ScreenTextTrack.Sample(time: $0.time, box: $0.box) },
                    drift: ScreenTextTrack.Drift(centre: driftCentre, heightChange: driftHeight),
                    meanConfidence: confidence
                )
            }
        }

        var key: String
        var aspect: Double
        var duration: Double
        var tracks: [Track]
    }
}

#if canImport(Vision) && canImport(AVFoundation) && !os(Windows)
import AVFoundation
import CoreGraphics
import ImageIO
import Vision

// MARK: - Recogniser

/// Reads the text in a video's picture on this Mac: frames are sampled twice
/// a second and compared cheaply, and Vision reads only those `ScreenTextSampler`
/// asks for, a few at once while the next frames are decoded. Nothing leaves
/// the machine.
public struct ScreenTextRecogniser: Sendable {
    /// Where frames come from.
    public enum Decoder: Sendable, Equatable {
        /// The system decoder, or ffmpeg for a video it cannot decode (AV1, VP9).
        case automatic
        case systemOnly
        case ffmpegOnly
    }

    public var settings: ScreenTextRecognitionSettings
    /// nil: nothing is cached.
    public var cache: ScreenTextRecognitionCache?
    public var locator: ComponentLocator
    public var decoder: Decoder

    public init(
        settings: ScreenTextRecognitionSettings = .standard,
        cache: ScreenTextRecognitionCache? = ScreenTextRecognitionCache(
            directory: ScreenTextRecognitionCache.defaultDirectory()
        ),
        locator: ComponentLocator = .standard,
        decoder: Decoder = .automatic
    ) {
        self.settings = settings
        self.cache = cache
        self.locator = locator
        self.decoder = decoder
    }

    /// The cached tracks of this video, if it was read before.
    public func cachedRecognition(video: URL, sourceLanguage: String?) -> ScreenTextRecognition? {
        guard let cache, let key = ScreenTextRecognitionCache.key(for: video, sourceLanguage: sourceLanguage) else {
            return nil
        }
        return cache.load(key: key)
    }

    /// The tracks of a video: from the cache, or read now and cached.
    public func recognise(
        video: URL,
        sourceLanguage: String?,
        constants: ScreenTextConstants = .standard,
        control: TaskControlToken? = nil,
        onEvent: @escaping @Sendable (ScreenTextRecognitionEvent) -> Void = { _ in }
    ) async throws -> ScreenTextRecognition {
        try await recognise(video: video, sourceLanguage: sourceLanguage, constants: constants, control: control) {
            try await observations(in: video, sourceLanguage: sourceLanguage, control: control, onEvent: onEvent)
        }
    }

    /// `recognise` with the scan handed in. A scan that was cancelled, even
    /// one that came back whole just as the job was cancelled, is not cached.
    func recognise(
        video: URL,
        sourceLanguage: String?,
        constants: ScreenTextConstants,
        control: TaskControlToken?,
        scanning: () async throws -> Scan
    ) async throws -> ScreenTextRecognition {
        let key = ScreenTextRecognitionCache.key(for: video, sourceLanguage: sourceLanguage)
        if let cache, let key, let cached = cache.load(key: key) { return cached }
        let scan = try await scanning()
        if Task.isCancelled || control?.isCancelled == true { throw MoongateError.cancelled }
        let recognition = ScreenTextRecognition(
            tracks: Self.tracks(from: scan, constants: constants, settings: settings),
            aspect: scan.aspect,
            duration: scan.duration
        )
        if let cache, let key { cache.store(recognition, key: key) }
        return recognition
    }

    public struct Scan: Sendable {
        public var observations: [ScreenTextObservation]
        public var aspect: Double
        public var duration: Double
        public var recognitionCount: Int
    }

    /// The tracks of a scan: each lasts until the frame after its last
    /// sighting, never past the end of the video.
    static func tracks(
        from scan: Scan,
        constants: ScreenTextConstants,
        settings: ScreenTextRecognitionSettings
    ) -> [ScreenTextTrack] {
        ScreenTextTracker.tracks(
            from: scan.observations, constants: constants, frameInterval: settings.sampleInterval
        ).map { track in
            var track = track
            if scan.duration.isFinite, scan.duration > track.start { track.end = min(track.end, scan.duration) }
            return track
        }
    }

    /// The frame observations for `ScreenTextTracker`. Boxes are fractions of
    /// the picture in display orientation, origin top-left.
    public func observations(
        in video: URL,
        sourceLanguage: String?,
        control: TaskControlToken? = nil,
        onEvent: @escaping @Sendable (ScreenTextRecognitionEvent) -> Void = { _ in }
    ) async throws -> Scan {
        let reader = try await makeReader(video: video, control: control)
        defer { reader.close() }
        do {
            return try await scan(reader: reader, sourceLanguage: sourceLanguage, control: control, onEvent: onEvent)
        } catch let error as ReaderGaveNothing {
            // The system said it could decode the track and then gave no picture: ffmpeg is tried.
            guard decoder == .automatic, reader is ScreenTextSystemFrameReader,
                  let ffmpeg = locator.locate(.ffmpeg) else {
                throw ScreenTextRecognitionError.cannotReadFrames(error.reason)
            }
            reader.close()
            let fallback = try ScreenTextFFmpegFrameReader(
                ffmpeg: URL(fileURLWithPath: ffmpeg.path), video: video, settings: settings, control: control
            )
            defer { fallback.close() }
            do {
                return try await scan(reader: fallback, sourceLanguage: sourceLanguage, control: control, onEvent: onEvent)
            } catch let error as ReaderGaveNothing {
                throw ScreenTextRecognitionError.cannotReadFrames(error.reason)
            }
        }
    }

    private func makeReader(video: URL, control: TaskControlToken?) async throws -> any ScreenTextFrameReading {
        if decoder != .ffmpegOnly, let reader = await ScreenTextSystemFrameReader.make(video: video, settings: settings) {
            return reader
        }
        guard decoder != .systemOnly, let ffmpeg = locator.locate(.ffmpeg) else {
            throw ScreenTextRecognitionError.cannotReadFrames(nil)
        }
        return try ScreenTextFFmpegFrameReader(
            ffmpeg: URL(fileURLWithPath: ffmpeg.path), video: video, settings: settings, control: control
        )
    }

    private func scan(
        reader: any ScreenTextFrameReading,
        sourceLanguage: String?,
        control: TaskControlToken?,
        onEvent: @escaping @Sendable (ScreenTextRecognitionEvent) -> Void
    ) async throws -> Scan {
        let request = Self.makeRequest(sourceLanguage: sourceLanguage, settings: settings)
        return try await scan(
            reader: reader,
            read: { image in try await Self.readText(in: image, request: request) },
            control: control,
            onEvent: onEvent
        )
    }

    /// How long a cancelled job's token goes unnoticed by the readings in flight at most.
    static let cancellationPollInterval: Duration = .milliseconds(50)

    /// The scan with the reading of one frame handed in (Vision, or a stand-in in tests).
    func scan(
        reader: any ScreenTextFrameReading,
        read: @escaping @Sendable (CGImage) async throws -> [ScreenTextFrameLine],
        control: TaskControlToken?,
        onEvent: @escaping @Sendable (ScreenTextRecognitionEvent) -> Void
    ) async throws -> Scan {
        var sampler = ScreenTextSampler(settings: settings)
        var aspect = 16.0 / 9.0
        var frames = 0
        var lastTime = 0.0
        var prepared = false
        let concurrent = max(1, settings.concurrentRecognitions)
        let readLines = read
        func isCancelled() -> Bool { Task.isCancelled || control?.isCancelled == true }

        // Readings run in tasks of their own, which do not inherit the scan's
        // cancellation: cancelling the scan, or the job's token, cancels them
        // at once, and no reading starts after that.
        let readings = ScreenTextReadingTasks<[ScreenTextFrameLine]>()
        defer { readings.cancelAll() }
        // The token has no way to call back: while readings may be in flight it is looked at often.
        let watcher: Task<Void, Never>? = control.map { control in
            Task {
                while !Task.isCancelled {
                    if control.isCancelled { readings.cancelAll(); return }
                    try? await Task.sleep(for: Self.cancellationPollInterval)
                }
            }
        }
        defer { watcher?.cancel() }
        return try await withTaskCancellationHandler {
            // Frames in order, each with its reading while that runs. They reach
            // the sampler in this order, so the result is the same as reading one
            // frame after the other; only the waiting overlaps.
            var queue: [QueuedFrame] = []
            // The last frame that was (or is being) read: the next decision compares with it.
            var lastRead: (time: Double, grid: [UInt8], hadText: Bool?)?

            /// Hands the frames up to and including the `count`-th one to the sampler.
            func settle(through count: Int) async throws {
                for _ in 0..<min(count, queue.count) {
                    let entry = queue[0]
                    let lines: [ScreenTextFrameLine]?
                    do {
                        lines = try await entry.reading?.value
                    } catch {
                        // A reading cut short by the cancellation says only that.
                        if isCancelled() { throw MoongateError.cancelled }
                        throw error
                    }
                    if isCancelled() { throw MoongateError.cancelled }
                    if let reading = entry.reading { readings.forget(reading) }
                    queue.removeFirst()
                    if let lines {
                        if lastRead?.time == entry.time { lastRead?.hadText = !lines.isEmpty }
                        prepared = true
                    }
                    sampler.add(time: entry.time, grid: entry.grid, lines: lines)
                    if prepared, let duration = reader.duration, duration > 0 {
                        onEvent(.progress(min(1, max(0, entry.time / duration))))
                    }
                }
            }

            while true {
                try await control?.gate()
                if isCancelled() { throw MoongateError.cancelled }
                guard let frame = try await reader.next() else { break }
                if frames == 0, frame.image.height > 0 {
                    aspect = Double(frame.image.width) / Double(frame.image.height)
                }
                frames += 1
                lastTime = frame.time
                let grid = Self.brightnessGrid(of: frame.image, settings: settings)

                var read = true
                if let last = lastRead {
                    switch ScreenTextSampler.decision(
                        time: frame.time, grid: grid, lastTime: last.time, lastGrid: last.grid, settings: settings
                    ) {
                    case .read: read = true
                    case .skip: read = false
                    case .readIfLastHadText:
                        if lastRead?.hadText == nil, let index = queue.lastIndex(where: { $0.reading != nil }) {
                            try await settle(through: index + 1)
                        }
                        read = lastRead?.hadText ?? false
                    }
                }
                if read {
                    if lastRead == nil { onEvent(.preparing) }
                    // At most `concurrent` readings at once: the oldest finishes first.
                    while queue.filter({ $0.reading != nil }).count >= concurrent,
                          let oldest = queue.firstIndex(where: { $0.reading != nil }) {
                        try await settle(through: oldest + 1)
                    }
                    if isCancelled() { throw MoongateError.cancelled }
                    let image = frame.image
                    queue.append(QueuedFrame(
                        time: frame.time, grid: grid,
                        reading: readings.start { try await readLines(image) }
                    ))
                    lastRead = (frame.time, grid, nil)
                } else {
                    queue.append(QueuedFrame(time: frame.time, grid: grid, reading: nil))
                }
            }
            try await settle(through: queue.count)
            if isCancelled() { throw MoongateError.cancelled }
            guard frames > 0 else { throw ReaderGaveNothing(reason: reader.failureReason) }
            sampler.finish()
            onEvent(.progress(1))
            return Scan(
                observations: sampler.observations,
                aspect: aspect,
                duration: reader.duration ?? lastTime + settings.sampleInterval,
                recognitionCount: sampler.recognitionCount
            )
        } onCancel: {
            readings.cancelAll()
        }
    }

    /// A sampled frame waiting for the sampler, with its reading if it is read.
    private struct QueuedFrame {
        var time: Double
        var grid: [UInt8]
        var reading: Task<[ScreenTextFrameLine], Error>?
    }

    /// No frame came out of a reader.
    private struct ReaderGaveNothing: Error {
        var reason: String?
    }

    // MARK: Vision

    static func makeRequest(sourceLanguage: String?, settings: ScreenTextRecognitionSettings) -> RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        request.minimumTextHeightFraction = Float(settings.minimumTextHeight)
        let supported = request.supportedRecognitionLanguages
        var languages: [Locale.Language] = []
        for identifier in [sourceLanguage, "en", "zh-Hans"].compactMap({ $0 }) {
            let wanted = Locale.Language(identifier: identifier)
            guard let code = wanted.languageCode else { continue }
            // Only a language this system recognises is handed over, as the system names it.
            let match = supported.first { $0.languageCode == code && (wanted.script == nil || $0.script == wanted.script) }
                ?? supported.first { $0.languageCode == code }
            if let match, !languages.contains(match) { languages.append(match) }
        }
        if !languages.isEmpty { request.recognitionLanguages = languages }
        return request
    }

    static func readText(in image: CGImage, request: RecognizeTextRequest) async throws -> [ScreenTextFrameLine] {
        let results: [RecognizedTextObservation]
        do {
            results = try await request.perform(on: image)
        } catch is CancellationError {
            throw MoongateError.cancelled
        } catch {
            throw ScreenTextRecognitionError.recognitionFailed(error.localizedDescription)
        }
        return results.compactMap { observation in
            guard let best = observation.topCandidates(1).first else { return nil }
            let text = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return ScreenTextFrameLine(
                text: text,
                box: Self.topLeftBox(
                    corners: [observation.topLeft, observation.topRight, observation.bottomLeft, observation.bottomRight]
                        .map { CGPoint(x: $0.x, y: $0.y) }
                ),
                confidence: Double(best.confidence)
            )
        }
    }

    /// Vision's corners (fractions, origin bottom-left) as a box with its
    /// origin at the top-left, kept inside the picture.
    static func topLeftBox(corners: [CGPoint]) -> ScreenTextBox {
        let xs = corners.map { Double($0.x) }
        let ys = corners.map { Double($0.y) }
        let minX = max(0, xs.min() ?? 0)
        let maxX = min(1, xs.max() ?? 0)
        let minY = max(0, ys.min() ?? 0)
        let maxY = min(1, ys.max() ?? 0)
        return ScreenTextBox(x: minX, y: 1 - maxY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    // MARK: Brightness grid

    /// Mean brightness of the picture in `gridColumns` × `gridRows` cells, row
    /// by row from the top.
    static func brightnessGrid(of image: CGImage, settings: ScreenTextRecognitionSettings) -> [UInt8] {
        let columns = settings.gridColumns
        let rows = settings.gridRows
        var cells = [UInt8](repeating: 0, count: columns * rows)
        cells.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: columns,
                height: rows,
                bitsPerComponent: 8,
                bytesPerRow: columns,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        }
        return cells
    }
}

// MARK: - Frames

struct ScreenTextFrame {
    var time: Double
    var image: CGImage
}

protocol ScreenTextFrameReading: AnyObject {
    /// Seconds, when known.
    var duration: Double? { get }
    /// Why no frame came, when the reader knows.
    var failureReason: String? { get }
    /// The next sampled frame in display orientation, or nil at the end.
    func next() async throws -> ScreenTextFrame?
    func close()
}

/// Frames through AVFoundation, for every codec this Mac decodes.
final class ScreenTextSystemFrameReader: ScreenTextFrameReading {
    let duration: Double?
    private(set) var failureReason: String?
    private let generator: AVAssetImageGenerator
    private let interval: Double
    private let total: Double
    private var index = 0
    private var consecutiveFailures = 0
    private var delivered = 0

    /// nil when the file has no video track AVFoundation can decode.
    static func make(video: URL, settings: ScreenTextRecognitionSettings) async -> ScreenTextSystemFrameReader? {
        let asset = AVURLAsset(url: video)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              (try? await track.load(.isDecodable)) == true,
              let duration = try? await asset.load(.duration).seconds,
              duration.isFinite, duration > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        // Boxes must be in the orientation the video is shown in.
        generator.appliesPreferredTrackTransform = true
        let side = CGFloat(settings.maximumLongSide)
        generator.maximumSize = CGSize(width: side, height: side)
        // A nearby frame is as good and much cheaper than the exact one.
        let tolerance = CMTime(seconds: settings.sampleInterval * 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        return ScreenTextSystemFrameReader(generator: generator, duration: duration, interval: settings.sampleInterval)
    }

    private init(generator: AVAssetImageGenerator, duration: Double, interval: Double) {
        self.generator = generator
        self.duration = duration
        self.total = duration
        self.interval = interval
    }

    func next() async throws -> ScreenTextFrame? {
        while true {
            let time = Double(index) * interval
            guard time < total else { return nil }
            index += 1
            do {
                let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
                consecutiveFailures = 0
                delivered += 1
                return ScreenTextFrame(time: time, image: image)
            } catch is CancellationError {
                throw MoongateError.cancelled
            } catch {
                failureReason = error.localizedDescription
                consecutiveFailures += 1
                // Nothing at the start: this decoder cannot show the video at all.
                // A stretch of bad frames later on: give up instead of skipping the rest.
                if delivered == 0, consecutiveFailures >= 3 { return nil }
                if consecutiveFailures >= 20 {
                    throw ScreenTextRecognitionError.cannotReadFrames(error.localizedDescription)
                }
            }
        }
    }

    func close() {
        generator.cancelAllCGImageGeneration()
    }
}

/// Frames through an ffmpeg pipe, for a video this Mac cannot decode itself
/// (AV1, VP9). ffmpeg writes grey frames at the sampling rate, scaled and in
/// display orientation, as YUV4MPEG2 (raw frames behind a one-line header that
/// names their size) into a named pipe; the pipe fills up while a frame is
/// being read, so ffmpeg never runs ahead.
final class ScreenTextFFmpegFrameReader: ScreenTextFrameReading, @unchecked Sendable {
    private let settings: ScreenTextRecognitionSettings
    private let control: TaskControlToken?
    private let directory: URL
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "moongate.screentext.ffmpeg")
    private let lock = NSLock()
    private var processTask: Task<ProcessOutcome?, Never>?
    private var processFinished = false
    private var closed = false
    private var reportedDuration: Double?
    private var lastErrorLine: String?
    private var sawData = false
    private var frameSize: (width: Int, height: Int)?
    private var index = 0
    /// `index`, readable off the reading queue.
    private var deliveredFrames = 0

    var duration: Double? { lock.withLock { reportedDuration } }
    var failureReason: String? { lock.withLock { lastErrorLine } }

    init(
        ffmpeg: URL,
        video: URL,
        settings: ScreenTextRecognitionSettings,
        control: TaskControlToken?,
        runner: any ProcessRunning = ProcessRunner()
    ) throws {
        self.settings = settings
        self.control = control
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-screentext-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ScreenTextRecognitionError.cannotReadFrames(error.localizedDescription)
        }
        let pipe = directory.appendingPathComponent("frames.y4m")
        guard mkfifo(pipe.path, 0o600) == 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw ScreenTextRecognitionError.cannotReadFrames(String(cString: strerror(errno)))
        }
        // Non-blocking, so opening does not wait for ffmpeg (it may never open the pipe).
        descriptor = open(pipe.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw ScreenTextRecognitionError.cannotReadFrames(String(cString: strerror(errno)))
        }

        let side = settings.maximumLongSide
        let rate = max(1, Int((1 / settings.sampleInterval).rounded()))
        // Every value is its own argument: no shell reads this, and the file
        // name is never part of an option.
        let arguments = [
            "-nostdin", "-hide_banner", "-nostats", "-loglevel", "info",
            "-i", video.standardizedFileURL.path,
            "-map", "0:v:0", "-an", "-sn", "-dn",
            "-vf", "fps=\(rate),scale=w='if(gte(iw,ih),min(\(side),iw),-2)':h='if(gte(iw,ih),-2,min(\(side),ih))',format=gray",
            "-f", "yuv4mpegpipe", "-y", pipe.path,
        ]
        let spec = ProcessSpec(executable: ffmpeg, arguments: arguments)
        // No stall watchdog: ffmpeg is silent by design while the reader is
        // busy (the pipe is full during the one-time recognition model
        // preparation, which can take a minute or two, and while paused).
        let options = ProcessRunOptions(
            lineStreams: [.stderr],
            stopPolicy: .terminateThenKill(grace: 2, scope: .tree),
            onStart: { [control] pid in control?.setActivePID(pid) }
        )
        let note: @Sendable (String) -> Void = { [weak self] line in self?.note(line) }
        let finished: @Sendable () -> Void = { [weak self] in self?.markProcessFinished() }
        processTask = Task {
            let outcome = try? await runner.run(spec, options: options) { _, line in note(line) }
            finished()
            return outcome
        }
    }

    private func markProcessFinished() {
        lock.withLock { processFinished = true }
    }

    deinit { close() }

    private func note(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        lock.withLock {
            if reportedDuration == nil, trimmed.hasPrefix("Duration:") {
                let value = trimmed.dropFirst("Duration:".count).prefix { $0 != "," }
                let parts = value.trimmingCharacters(in: .whitespaces).split(separator: ":").compactMap { Double($0) }
                if parts.count == 3 {
                    let seconds = parts[0] * 3600 + parts[1] * 60 + parts[2]
                    if seconds > 0 { reportedDuration = seconds }
                }
            }
            if !trimmed.isEmpty { lastErrorLine = String(trimmed.prefix(200)) }
        }
    }

    func next() async throws -> ScreenTextFrame? {
        let frame = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ScreenTextFrame?, Error>) in
                queue.async { [self] in
                    continuation.resume(with: Result { try readFrame() })
                }
            }
        } onCancel: {
            self.close()
        }
        if frame == nil { try await checkStreamEndedCleanly() }
        return frame
    }

    /// The stream ending is not the video ending: ffmpeg may have died partway
    /// (a damaged segment, out of memory, killed from outside). Frames read up
    /// to then would pass for the whole video and be cached as such, so a
    /// stream that ends with ffmpeg failing is an error, not a short video.
    ///
    /// Before the first frame nothing is claimed either way: the caller reports
    /// "no frame came" with ffmpeg's own last line.
    private func checkStreamEndedCleanly() async throws {
        let (framesRead, isClosed) = lock.withLock { (deliveredFrames, closed) }
        guard framesRead > 0, !isClosed, control?.isCancelled != true, !Task.isCancelled else { return }
        let outcome = await processTask?.value
        // Cancelled or closed while waiting: the caller's own cancellation check speaks.
        if lock.withLock({ closed }) || control?.isCancelled == true || Task.isCancelled { return }
        guard let outcome, outcome.endReason == .exited, !outcome.signaled, outcome.status == 0 else {
            throw ScreenTextRecognitionError.cannotReadFrames(failureReason)
        }
    }

    func close() {
        let alreadyClosed = lock.withLock { () -> Bool in
            let was = closed
            closed = true
            return was
        }
        guard !alreadyClosed else { return }
        processTask?.cancel()
        control?.setActivePID(0)
        // After any read in flight: it ends when ffmpeg, stopped above, closes the pipe.
        queue.async { [descriptor, directory] in
            Darwin.close(descriptor)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: Reading (on `queue`)

    private func readFrame() throws -> ScreenTextFrame? {
        if frameSize == nil {
            guard let header = try readLine() else { return nil }
            guard header.hasPrefix("YUV4MPEG2") else {
                throw ScreenTextRecognitionError.cannotReadFrames(failureReason)
            }
            var width = 0
            var height = 0
            for field in header.split(separator: " ").dropFirst() {
                if field.hasPrefix("W") { width = Int(field.dropFirst()) ?? 0 }
                if field.hasPrefix("H") { height = Int(field.dropFirst()) ?? 0 }
            }
            // A size ffmpeg would never write for these arguments is not trusted.
            guard (1...4096).contains(width), (1...4096).contains(height) else {
                throw ScreenTextRecognitionError.cannotReadFrames(failureReason)
            }
            frameSize = (width, height)
        }
        guard let size = frameSize, let marker = try readLine() else { return nil }
        guard marker.hasPrefix("FRAME") else { throw ScreenTextRecognitionError.cannotReadFrames(failureReason) }
        guard let pixels = try read(count: size.width * size.height), pixels.count == size.width * size.height,
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(
                  width: size.width,
                  height: size.height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: size.width,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else { return nil }
        let time = Double(index) * settings.sampleInterval
        index += 1
        lock.withLock { deliveredFrames = index }
        return ScreenTextFrame(time: time, image: image)
    }

    /// A header line without its line break; nil at the end of the stream.
    private func readLine() throws -> String? {
        var bytes: [UInt8] = []
        while bytes.count < 512 {
            guard let byte = try read(count: 1)?.first else { return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self) }
            if byte == 0x0A { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        throw ScreenTextRecognitionError.cannotReadFrames(failureReason)
    }

    /// Exactly `count` bytes, or nil when the stream ended first.
    ///
    /// Until ffmpeg has written something the pipe is looked at without waiting (ffmpeg
    /// may never open it). From then on a read waits for ffmpeg: waiting with `poll`
    /// misses most wake-ups of a named pipe on macOS and made a frame take seconds.
    /// A waiting read ends when ffmpeg does, which is how cancelling and `close` end it.
    private func read(count: Int) throws -> Data? {
        var data = Data(capacity: count)
        var buffer = [UInt8](repeating: 0, count: min(count, 1 << 16))
        while data.count < count {
            let (isClosed, finished) = lock.withLock { (closed, processFinished) }
            if isClosed || control?.isCancelled == true { throw MoongateError.cancelled }
            let wanted = min(count - data.count, buffer.count)
            let got = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, wanted) }
            if got > 0 {
                data.append(contentsOf: buffer[0..<got])
                if !sawData {
                    sawData = true
                    let flags = fcntl(descriptor, F_GETFL)
                    if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) }
                }
            } else if got == 0 {
                // No writer: ffmpeg is done, or it has not opened the pipe yet.
                if finished || sawData { return nil }
                usleep(20_000)
            } else if errno == EAGAIN {
                // Opened by ffmpeg, nothing written yet.
                usleep(5_000)
            } else if errno != EINTR {
                throw ScreenTextRecognitionError.cannotReadFrames(String(cString: strerror(errno)))
            }
        }
        return data
    }
}

// MARK: - Crops

/// Small pictures of the area around a text, for the selection step when the
/// person allowed screenshots to be sent.
public struct ScreenTextFrameGrabber: Sendable {
    /// The box grows by this share on every side.
    public static let boxExpansion = 0.4
    public static let maximumLongSide = 384
    public static let jpegQuality = 0.6

    public let video: URL
    public var locator: ComponentLocator

    public init(video: URL, locator: ComponentLocator = .standard) {
        self.video = video
        self.locator = locator
    }

    /// A JPEG of the area around `box` at `time`, or nil when no frame can be had.
    public func jpegCrop(time: Double, box: ScreenTextBox) async -> Data? {
        guard let frame = await frame(at: time) else { return nil }
        return Self.jpegCrop(of: frame, box: box)
    }

    private func frame(at time: Double) async -> CGImage? {
        let asset = AVURLAsset(url: video)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           (try? await track.load(.isDecodable)) == true {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1280, height: 1280)
            let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            if let image = try? await generator.image(at: CMTime(seconds: max(0, time), preferredTimescale: 600)).image {
                return image
            }
        }
        guard let ffmpeg = locator.locate(.ffmpeg) else { return nil }
        let arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-ss", String(format: "%.3f", max(0, time)),
            "-i", video.standardizedFileURL.path,
            "-map", "0:v:0", "-frames:v", "1",
            "-vf", "scale=w='if(gte(iw,ih),min(1280,iw),-2)':h='if(gte(iw,ih),-2,min(1280,ih))'",
            "-f", "image2pipe", "-c:v", "mjpeg", "-q:v", "4", "-",
        ]
        let outcome = try? await ProcessRunner().run(
            ProcessSpec(executable: URL(fileURLWithPath: ffmpeg.path), arguments: arguments),
            options: ProcessRunOptions(
                lineStreams: [], collectStdout: true, timeout: 30, stopPolicy: .killTree
            )
        )
        guard let data = outcome?.stdout, !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func jpegCrop(of frame: CGImage, box: ScreenTextBox) -> Data? {
        guard box.isUsable else { return nil }
        let width = Double(frame.width)
        let height = Double(frame.height)
        let growX = box.width * boxExpansion
        let growY = box.height * boxExpansion
        let minX = max(0, box.x - growX) * width
        let minY = max(0, box.y - growY) * height
        let maxX = min(1, box.maxX + growX) * width
        let maxY = min(1, box.maxY + growY) * height
        let area = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).integral
        // CGImage cropping counts rows from the top, like the box.
        guard area.width >= 2, area.height >= 2, let cropped = frame.cropping(to: area) else { return nil }
        let scale = min(1, Double(maximumLongSide) / Double(max(cropped.width, cropped.height)))
        let target = (
            width: max(1, Int((Double(cropped.width) * scale).rounded())),
            height: max(1, Int((Double(cropped.height) * scale).rounded()))
        )
        guard let context = CGContext(
            data: nil,
            width: target.width,
            height: target.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        guard let scaled = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(
            destination, scaled, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary
        )
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
#endif

/// Tasks started beside a scan that are all cancelled together: when the scan
/// is cancelled (they do not inherit that) or when it ends. A task started
/// after that never runs its work: it fails with `CancellationError` at once.
final class ScreenTextReadingTasks<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var running: Set<Task<Value, Error>> = []
    private var cancelled = false

    func start(_ operation: @escaping @Sendable () async throws -> Value) -> Task<Value, Error> {
        if lock.withLock({ cancelled }) { return Task { throw CancellationError() } }
        let task = Task(operation: operation)
        let cancelNow = lock.withLock {
            if !cancelled { running.insert(task) }
            return cancelled
        }
        if cancelNow { task.cancel() }
        return task
    }

    /// A task whose result was taken: nothing is left to cancel.
    func forget(_ task: Task<Value, Error>) {
        _ = lock.withLock { running.remove(task) }
    }

    func cancelAll() {
        let tasks = lock.withLock {
            cancelled = true
            defer { running.removeAll() }
            return running
        }
        for task in tasks { task.cancel() }
    }

    var runningCount: Int { lock.withLock { running.count } }
}
