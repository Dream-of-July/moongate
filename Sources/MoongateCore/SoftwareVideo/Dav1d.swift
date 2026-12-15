#if canImport(CDav1dShim)
import CDav1dShim
import CoreMedia
import Foundation

/// libdav1d, opened at run time from Homebrew (the app already relies on
/// Homebrew's ffmpeg, which depends on it). Nothing links against it, so the
/// app builds and runs without it; software AV1 playback is then simply
/// unavailable and the existing conversion path is used.
public enum Dav1dLibrary {
    /// Where Homebrew puts the library on Apple silicon and on Intel. The
    /// file name pins the ABI (soname 7 = API major 7, what the shim was
    /// written against); the shim checks the API version again after loading.
    public static let candidatePaths = [
        "/opt/homebrew/opt/dav1d/lib/libdav1d.7.dylib",
        "/usr/local/opt/dav1d/lib/libdav1d.7.dylib",
    ]

    /// The oldest library accepted. 1.4.0 fixed CVE-2024-1580 (an integer
    /// overflow on very large frames); the decoder reads downloaded files
    /// inside the app's own process, so an older library is not used.
    public static let minimumVersion = [1, 4, 0]

    public struct LoadError: Error, CustomStringConvertible {
        /// Path and reason for every candidate tried.
        public let attempts: [(path: String, reason: String)]
        public var description: String {
            attempts.map { "\($0.path): \($0.reason)" }.joined(separator: "; ")
        }
    }

    /// The version string ("1.5.3") of the loaded library, or why none loaded.
    /// Loaded once per process, on first use.
    public static let shared: Result<String, LoadError> = load(candidatePaths)

    /// Loads the first candidate that opens. Idempotent: once a library is
    /// loaded, later calls return its version.
    public static func load(_ paths: [String]) -> Result<String, LoadError> {
        var attempts: [(String, String)] = []
        for path in paths {
            if !mg_dav1d_is_loaded() && !FileManager.default.fileExists(atPath: path) {
                attempts.append((path, "not found"))
                continue
            }
            var message = [CChar](repeating: 0, count: 512)
            if mg_dav1d_load(path, &message, message.count) == MG_OK {
                let version = String(cString: mg_dav1d_version())
                if isAcceptable(version) { return .success(version) }
                // The library stays mapped (unloading a library with running
                // threads is not safe), but no decoder is ever opened on it.
                return .failure(LoadError(attempts: [(path, "version \(version) is older than \(minimumVersion.map(String.init).joined(separator: "."))")]))
            }
            attempts.append((path, String(cString: message)))
        }
        return .failure(LoadError(attempts: attempts))
    }

    /// Whether a version string ("1.5.3", "1.5.3-12-gabc") is at least `minimumVersion`.
    static func isAcceptable(_ version: String) -> Bool {
        let numbers = version.split(whereSeparator: { !$0.isNumber && $0 != "." }).first?
            .split(separator: ".").compactMap { Int($0) } ?? []
        guard numbers.count >= 2 else { return false }
        for (have, need) in zip(numbers + [0, 0], minimumVersion) where have != need { return have > need }
        return true
    }

    public static var isAvailable: Bool {
        if case .success = shared { return true }
        return false
    }
}

/// One compressed AV1 temporal unit (an MP4 sample).
public struct CompressedSample {
    public let presentationTime: CMTime
    public let duration: CMTime
    public let isSync: Bool
    /// Holds the bytes: a CMSampleBuffer from AVAssetReader, or Data.
    private let storage: Storage
    private enum Storage {
        case sampleBuffer(CMBlockBuffer)
        case data(Data)
    }

    /// - timeOffset: added to the buffer's timestamp. AVAssetReader stamps
    ///   passthrough samples in the track's media time; the offset moves
    ///   them onto the asset's timeline (see `TrackTimeline`).
    public init(sampleBuffer: CMSampleBuffer, timeOffset: CMTime = .zero) {
        presentationTime = timeOffset == .zero ? sampleBuffer.presentationTimeStamp
                                               : sampleBuffer.presentationTimeStamp + timeOffset
        duration = sampleBuffer.duration
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        isSync = !notSync
        storage = sampleBuffer.dataBuffer.map { .sampleBuffer($0) } ?? .data(Data())
    }

    public init(data: Data, presentationTime: CMTime, duration: CMTime, isSync: Bool) {
        self.presentationTime = presentationTime
        self.duration = duration
        self.isSync = isSync
        storage = .data(data)
    }

    public var byteCount: Int {
        switch storage {
        case .sampleBuffer(let block): return CMBlockBufferGetDataLength(block)
        case .data(let data): return data.count
        }
    }

    /// Calls `body` with the sample's bytes, contiguous. A contiguous block
    /// buffer (the usual case for passthrough reads) is not copied.
    public func withBytes<R>(_ body: (UnsafePointer<UInt8>, Int) throws -> R) rethrows -> R {
        switch storage {
        case .data(let data):
            return try data.withUnsafeBytes { raw in
                try body(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count)
            }
        case .sampleBuffer(let block):
            let length = CMBlockBufferGetDataLength(block)
            var contiguousLength = 0
            var pointer: UnsafeMutablePointer<CChar>?
            if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguousLength,
                                           totalLengthOut: nil, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
               contiguousLength == length, let pointer {
                return try pointer.withMemoryRebound(to: UInt8.self, capacity: length) { try body($0, length) }
            }
            var copy = [UInt8](repeating: 0, count: length)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &copy)
            return try copy.withUnsafeBufferPointer { try body($0.baseAddress!, length) }
        }
    }
}

/// Where compressed samples come from: AVAssetReader for local MP4/MOV (later,
/// perhaps, a byte-range MP4 reader for streaming).
public protocol CompressedVideoSource: AnyObject {
    /// The next sample in decode order, or nil at the end (or on failure,
    /// which `failure` then describes).
    func nextSample() -> CompressedSample?
    var failure: Error? { get }
    func cancel()
}

/// A decoded picture. Keeps dav1d's frame buffer alive until released.
public final class DecodedPicture {
    fileprivate(set) var raw: MGPicture
    /// The timescale the sample timestamps were given in.
    public let timescale: CMTimeScale

    fileprivate init(raw: MGPicture, timescale: CMTimeScale) {
        self.raw = raw
        self.timescale = timescale
    }

    deinit { mg_picture_release(&raw) }

    public var width: Int { Int(raw.width) }
    public var height: Int { Int(raw.height) }
    public var bitsPerComponent: Int { Int(raw.bits_per_component) }
    /// 0 = 4:0:0, 1 = 4:2:0, 2 = 4:2:2, 3 = 4:4:4.
    public var layout: Int { Int(raw.layout) }
    public var presentationTime: CMTime { CMTime(value: raw.timestamp, timescale: timescale) }
    /// Zero when the container gave the sample no duration.
    public var duration: CMTime { CMTime(value: raw.duration, timescale: timescale) }
    public var startsNewSequence: Bool { raw.new_sequence }

    /// Colour as signalled in the AV1 sequence header (H.273 code points).
    public var signalledColor: SignalledColor {
        SignalledColor(primaries: Int(raw.color_primaries), transfer: Int(raw.transfer),
                       matrix: Int(raw.matrix), fullRange: raw.full_range != 0,
                       chromaPosition: Int(raw.chroma_position))
    }

    public var contentLight: (maxCLL: UInt16, maxFALL: UInt16)? {
        raw.has_content_light ? (raw.max_content_light, raw.max_frame_average_light) : nil
    }

    /// Mastering display metadata in SMPTE ST 2086 units (chromaticity in
    /// 0.00002, luminance in 0.0001 cd/m2), primaries in G, B, R order: the
    /// layout CoreVideo's MasteringDisplayColorVolume attachment uses.
    public var masteringDisplayST2086: Data? {
        guard raw.has_mastering_display else { return nil }
        var p = raw
        let primaries = withUnsafeBytes(of: &p.display_primaries) { Array($0.bindMemory(to: UInt16.self)) }
        // AV1 order is R, G, B; ST 2086 / HEVC SEI order is G, B, R.
        let order = [1, 2, 0]
        func chroma(_ v: UInt16) -> UInt16 { UInt16((UInt32(v) * 50_000 + 32_768) / 65_536) }
        var bytes = Data()
        func put16(_ v: UInt16) { bytes.append(UInt8(v >> 8)); bytes.append(UInt8(v & 0xff)) }
        func put32(_ v: UInt32) { put16(UInt16(v >> 16)); put16(UInt16(v & 0xffff)) }
        for c in order {
            put16(chroma(primaries[c * 2]))
            put16(chroma(primaries[c * 2 + 1]))
        }
        let white = withUnsafeBytes(of: &p.white_point) { Array($0.bindMemory(to: UInt16.self)) }
        put16(chroma(white[0]))
        put16(chroma(white[1]))
        put32(UInt32((UInt64(raw.max_luminance) * 10_000) / 256))     // 24.8 -> 0.0001 cd/m2
        put32(UInt32((UInt64(raw.min_luminance) * 10_000) / 16_384))  // 18.14 -> 0.0001 cd/m2
        return bytes
    }

    /// Copies the planes into a locked bi-planar pixel buffer.
    func copy(intoY y: UnsafeMutableRawPointer, yStride: Int, uv: UnsafeMutableRawPointer, uvStride: Int) {
        let yp = y.assumingMemoryBound(to: UInt8.self)
        let uvp = uv.assumingMemoryBound(to: UInt8.self)
        if raw.bits_per_component > 8 {
            mg_copy_x420(&raw, yp, yStride, uvp, uvStride)
        } else {
            mg_copy_nv12(&raw, yp, yStride, uvp, uvStride)
        }
    }
}

/// H.273 colour code points as the bitstream states them (2 = unspecified).
public struct SignalledColor: Equatable, CustomStringConvertible {
    public var primaries: Int
    public var transfer: Int
    public var matrix: Int
    public var fullRange: Bool
    /// 0 unknown, 1 vertical (left), 2 colocated (top-left).
    public var chromaPosition: Int

    public init(primaries: Int, transfer: Int, matrix: Int, fullRange: Bool, chromaPosition: Int) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.fullRange = fullRange
        self.chromaPosition = chromaPosition
    }

    public var description: String { "pri=\(primaries) trc=\(transfer) mtx=\(matrix) full=\(fullRange) chr=\(chromaPosition)" }
}

/// A dav1d decoder context. Not thread-safe: use it from one thread.
public final class Dav1dDecoder {
    public struct Configuration {
        /// 0 = all logical cores (dav1d default).
        public var threads = 0
        /// 0 = dav1d default, ceil(sqrt(threads)) frames in flight.
        public var maxFrameDelay = 0
        public var applyFilmGrain = true
        /// The largest picture accepted, in pixels (dav1d refuses larger
        /// ones before allocating). 4K either way up, with DCI 4K's width.
        public var frameSizeLimit = 4096 * 2304
        public init() {}
    }

    public enum DecodeError: Error, CustomStringConvertible {
        case libraryUnavailable(String)
        case dav1d(Int32, String)
        public var description: String {
            switch self {
            case .libraryUnavailable(let why): return "libdav1d unavailable: \(why)"
            case .dav1d(let code, let step): return "dav1d \(step) failed (\(code))"
            }
        }
        /// dav1d answers "invalid data" (EINVAL) for a frame it cannot
        /// parse or whose references are missing: skipping to the next
        /// keyframe can help. Everything else it reports (a picture larger
        /// than the size limit, an unsupported feature, no memory) would
        /// come back at every keyframe.
        public var isDamagedData: Bool {
            if case .dav1d(let code, _) = self { return code == -EINVAL }
            return false
        }
    }

    private let context: OpaquePointer
    /// The timescale every timestamp handed to dav1d is expressed in: the
    /// first sample's, kept for the decoder's life. dav1d carries a bare
    /// integer per frame and returns frames several samples later, so the
    /// scale must not depend on which sample was read last.
    private var timescale: CMTimeScale = 0
    private var sourceEnded = false
    /// Presentation time of the sample most recently handed to dav1d since
    /// the last flush. After a decode error the renderer resumes at the
    /// first keyframe after this.
    public private(set) var lastSentTime = CMTime.invalid
    /// get_picture calls answered "again" since the last send. dav1d drains
    /// its frame threads on the second call in a row, so at the end of the
    /// source only two in a row mean everything was returned.
    private var emptyPollsSinceSend = 0
    /// Samples handed to dav1d since the last flush.
    public private(set) var samplesSent = 0

    public init(_ configuration: Configuration = Configuration()) throws {
        if case .failure(let error) = Dav1dLibrary.shared {
            throw DecodeError.libraryUnavailable(error.description)
        }
        var config = MGDecoderConfig(threads: Int32(configuration.threads),
                                     max_frame_delay: Int32(configuration.maxFrameDelay),
                                     apply_grain: configuration.applyFilmGrain ? 1 : 0,
                                     decode_frame_type: 0,
                                     frame_size_limit: UInt32(configuration.frameSizeLimit))
        var out: OpaquePointer?
        let result = mg_decoder_open(&config, &out)
        guard result == MG_OK, let out else { throw DecodeError.dav1d(result, "open") }
        context = out
    }

    deinit { mg_decoder_close(context) }

    /// Forgets everything queued, for a seek. The next sample must be a keyframe.
    public func flush() {
        mg_decoder_flush(context)
        sourceEnded = false
        emptyPollsSinceSend = 0
        samplesSent = 0
        lastSentTime = .invalid
        awaitingKeyframe = false
    }

    /// After a decode error: forgets everything queued and takes decoding up
    /// again at the next keyframe of the same source, skipping the samples
    /// in between (they depend on the damaged frame and would fail too).
    public func resynchronize() {
        mg_decoder_flush(context)
        emptyPollsSinceSend = 0
        awaitingKeyframe = true
    }

    private var awaitingKeyframe = false
    /// Samples skipped by `resynchronize()` while waiting for a keyframe.
    public private(set) var samplesSkipped = 0

    private func rescaled(_ time: CMTime) -> CMTime {
        time.timescale == timescale ? time : CMTimeConvertScale(time, timescale: timescale, method: .roundHalfAwayFromZero)
    }

    /// The next picture in presentation order, pulling samples from `source`
    /// as needed; nil once the source ended and everything was drained.
    ///
    /// Follows dav1d's documented loop: per iteration send one unit (or retry
    /// the pending one), then ask for one picture. Asking twice without
    /// sending makes dav1d drain its frame threads, which would serialise
    /// decoding, so that only happens once the source has ended.
    public func decodeNext(from source: CompressedVideoSource) throws -> DecodedPicture? {
        while true {
            if mg_decoder_has_pending(context) {
                let r = mg_decoder_send_pending(context)
                if r < 0 { throw DecodeError.dav1d(r, "send") }
            } else if !sourceEnded {
                if let sample = source.nextSample() {
                    if awaitingKeyframe {
                        guard sample.isSync else { samplesSkipped += 1; continue }
                        awaitingKeyframe = false
                    }
                    if timescale == 0 { timescale = max(sample.presentationTime.timescale, 1) }
                    let pts = rescaled(sample.presentationTime)
                    // 0 = unknown: the caller substitutes the track's frame duration.
                    let duration = sample.duration.isValid && sample.duration > .zero ? rescaled(sample.duration).value : 0
                    lastSentTime = sample.presentationTime
                    let r = sample.withBytes { bytes, count in
                        mg_decoder_send(context, bytes, count, pts.value, duration)
                    }
                    // Counted even when dav1d refuses it: the sample is gone either way.
                    samplesSent += 1
                    emptyPollsSinceSend = 0
                    if r < 0 { throw DecodeError.dav1d(r, "send") }
                } else {
                    sourceEnded = true
                    if let failure = source.failure { throw failure }
                }
            }
            var picture = MGPicture()
            let r = mg_decoder_get_picture(context, &picture)
            if r == MG_OK { return DecodedPicture(raw: picture, timescale: timescale) }
            if r != MG_AGAIN { throw DecodeError.dav1d(r, "get_picture") }
            emptyPollsSinceSend += 1
            if sourceEnded && !mg_decoder_has_pending(context) && emptyPollsSinceSend >= 2 { return nil }  // drained
        }
    }
}
#endif
