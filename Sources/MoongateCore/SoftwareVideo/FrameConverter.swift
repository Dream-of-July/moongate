#if canImport(CDav1dShim)
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// The colour tags a frame carries, as CoreVideo attachment values.
public struct ColorTags: Equatable {
    public var primaries: CFString?
    public var transfer: CFString?
    public var matrix: CFString?
    public var fullRange: Bool
    public var chromaLocation: CFString?
    /// ContentLightLevelInfo (4 bytes) and MasteringDisplayColorVolume (24 bytes).
    public var contentLightLevel: Data?
    public var masteringDisplay: Data?

    public var isPQ: Bool { transfer.map { $0 == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ } ?? false }
    public var isHLG: Bool { transfer.map { $0 == kCVImageBufferTransferFunction_ITU_R_2100_HLG } ?? false }
    public var isHDR: Bool { isPQ || isHLG }

    /// The bitstream's tags first; where it says "unspecified", the
    /// container's (MP4 `colr` box); where both are silent, BT.709 for HD and
    /// larger, which is what AVFoundation assumes for untagged HD video.
    ///
    /// Measured: a PQ test file whose container said BT.2020/PQ while its
    /// sequence header said "unspecified", so the fallback matters.
    public static func resolve(signalled: SignalledColor, container: CMFormatDescription?,
                               width: Int, height: Int,
                               contentLight: Data?, mastering: Data?) -> ColorTags {
        let ext = container.map { CMFormatDescriptionGetExtensions($0) as? [CFString: Any] ?? [:] } ?? [:]
        func code(_ value: Int, _ map: (Int32) -> Unmanaged<CFString>?) -> CFString? {
            value == 2 ? nil : map(Int32(value))?.takeUnretainedValue()
        }
        func string(_ key: CFString) -> CFString? { (ext[key] as? String).map { $0 as CFString } }
        let hd = width >= 1280 || height >= 720
        let matrix = code(signalled.matrix, CVYCbCrMatrixGetStringForIntegerCodePoint)
            ?? string(kCMFormatDescriptionExtension_YCbCrMatrix)
            ?? (hd ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4)
        // A BT.2020 matrix with no primaries stated (seen in a test file):
        // BT.2020 primaries go with it. The transfer cannot be guessed
        // (SDR, PQ or HLG), so it stays the SDR default.
        let wide = matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020
        var tags = ColorTags(
            primaries: code(signalled.primaries, CVColorPrimariesGetStringForIntegerCodePoint)
                ?? string(kCMFormatDescriptionExtension_ColorPrimaries)
                ?? (wide ? kCVImageBufferColorPrimaries_ITU_R_2020
                    : hd ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_SMPTE_C),
            transfer: code(signalled.transfer, CVTransferFunctionGetStringForIntegerCodePoint)
                ?? string(kCMFormatDescriptionExtension_TransferFunction)
                ?? kCVImageBufferTransferFunction_ITU_R_709_2,
            matrix: matrix,
            fullRange: signalled.fullRange || (ext[kCMFormatDescriptionExtension_FullRangeVideo] as? Bool ?? false),
            chromaLocation: nil,
            contentLightLevel: contentLight ?? ext[kCMFormatDescriptionExtension_ContentLightLevelInfo] as? Data,
            masteringDisplay: mastering ?? ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] as? Data)
        switch signalled.chromaPosition {
        case 1: tags.chromaLocation = kCVImageBufferChromaLocation_Left
        case 2: tags.chromaLocation = kCVImageBufferChromaLocation_TopLeft
        default: tags.chromaLocation = string(kCMFormatDescriptionExtension_ChromaLocationTopField)
        }
        return tags
    }

    func attach(to buffer: CVBuffer) {
        func set(_ key: CFString, _ value: CFTypeRef?) {
            if let value { CVBufferSetAttachment(buffer, key, value, .shouldPropagate) }
            else { CVBufferRemoveAttachment(buffer, key) }
        }
        set(kCVImageBufferColorPrimariesKey, primaries)
        set(kCVImageBufferTransferFunctionKey, transfer)
        set(kCVImageBufferYCbCrMatrixKey, matrix)
        set(kCVImageBufferChromaLocationTopFieldKey, chromaLocation)
        set(kCVImageBufferChromaLocationBottomFieldKey, chromaLocation)
        set(kCVImageBufferContentLightLevelInfoKey, contentLightLevel as CFData?)
        set(kCVImageBufferMasteringDisplayColorVolumeKey, masteringDisplay as CFData?)
    }
}

/// Turns dav1d pictures into CMSampleBuffers of IOSurface-backed pixel
/// buffers from a bounded pool. Not thread-safe: use from the decode thread.
public final class FrameConverter {
    public enum ConvertError: Error, CustomStringConvertible {
        case unsupportedLayout(Int, bits: Int)
        case coreVideo(CVReturn, String)
        public var description: String {
            switch self {
            case .unsupportedLayout(let layout, let bits): return "unsupported chroma layout \(layout) at \(bits) bits"
            case .coreVideo(let code, let step): return "\(step) failed (\(code))"
            }
        }
    }

    /// The pool never holds more than this many buffers; asking for another
    /// returns nil until the renderer lets one go.
    public let maximumBuffers: Int
    private var pool: CVPixelBufferPool?
    private var poolKey: (width: Int, height: Int, format: OSType)?
    private var formatDescription: CMVideoFormatDescription?
    /// Extra pixel buffer attributes, e.g. the renderer's recommended ones.
    private let extraAttributes: [CFString: Any]

    /// Seconds the last plane copy took (the renderer counts it as decode work).
    public private(set) var lastCopyDuration: Double = 0

    public init(maximumBuffers: Int, extraAttributes: [CFString: Any] = [:]) {
        self.maximumBuffers = maximumBuffers
        self.extraAttributes = extraAttributes
    }

    public static func pixelFormat(bits: Int, fullRange: Bool) -> OSType {
        if bits > 8 {
            return fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                             : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }
        return fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                         : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    /// A sample buffer for `picture`, or nil when the pool is at its limit
    /// (the caller waits for the renderer to release a frame and retries).
    /// - duration: overrides the picture's own (for samples that carry none).
    public func makeSampleBuffer(_ picture: DecodedPicture, tags: ColorTags, duration: CMTime? = nil) throws -> CMSampleBuffer? {
        guard picture.layout == 1, picture.bitsPerComponent <= 10 else {
            throw ConvertError.unsupportedLayout(picture.layout, bits: picture.bitsPerComponent)
        }
        let format = Self.pixelFormat(bits: picture.bitsPerComponent, fullRange: tags.fullRange)
        try preparePool(width: picture.width, height: picture.height, format: format)
        var buffer: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey: maximumBuffers] as CFDictionary
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool!, aux, &buffer)
        if status == kCVReturnWouldExceedAllocationThreshold { return nil }
        guard status == kCVReturnSuccess, let buffer else { throw ConvertError.coreVideo(status, "pool buffer") }
        let start = DispatchTime.now().uptimeNanoseconds
        CVPixelBufferLockBaseAddress(buffer, [])
        picture.copy(intoY: CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!,
                     yStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                     uv: CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!,
                     uvStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        lastCopyDuration = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9

        tags.attach(to: buffer)

        if formatDescription == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: buffer) {
            var description: CMVideoFormatDescription?
            let r = CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                                 formatDescriptionOut: &description)
            guard r == noErr, let description else { throw ConvertError.coreVideo(r, "format description") }
            formatDescription = description
        }
        var timing = CMSampleTimingInfo(duration: duration ?? picture.duration, presentationTimeStamp: picture.presentationTime,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let r = CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
                                                         formatDescription: formatDescription!,
                                                         sampleTiming: &timing, sampleBufferOut: &sample)
        guard r == noErr, let sample else { throw ConvertError.coreVideo(r, "sample buffer") }
        return sample
    }

    private func preparePool(width: Int, height: Int, format: OSType) throws {
        if let key = poolKey, key.width == width, key.height == height, key.format == format { return }
        var attributes: [CFString: Any] = extraAttributes
        attributes[kCVPixelBufferPixelFormatTypeKey] = format
        attributes[kCVPixelBufferWidthKey] = width
        attributes[kCVPixelBufferHeightKey] = height
        attributes[kCVPixelBufferIOSurfacePropertiesKey] = [:] as CFDictionary
        attributes[kCVPixelBufferMetalCompatibilityKey] = true
        let poolAttributes = [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary
        var newPool: CVPixelBufferPool?
        let r = CVPixelBufferPoolCreate(nil, poolAttributes, attributes as CFDictionary, &newPool)
        guard r == kCVReturnSuccess, let newPool else { throw ConvertError.coreVideo(r, "pool") }
        pool = newPool
        poolKey = (width, height, format)
        formatDescription = nil
    }
}
#endif
