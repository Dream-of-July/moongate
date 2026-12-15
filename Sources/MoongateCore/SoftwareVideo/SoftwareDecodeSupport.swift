#if canImport(CDav1dShim)
import CoreMedia
import Foundation

/// Which AV1 pictures this app can draw itself (TV4), decided from the file
/// alone, before anything is decoded. What it accepts is what the converter
/// and the frame size limit handle; everything else keeps the conversion path.
public enum SoftwareDecodeSupport {
    /// The largest picture, either way up: DCI 4K. The decoder refuses larger
    /// ones too (`Dav1dDecoder.Configuration.frameSizeLimit`).
    public static let maximumLongSide = 4096
    public static let maximumShortSide = 2304

    /// What the `av1C` box of an MP4 or MOV sample entry says about the stream.
    public struct StreamShape: Equatable {
        /// 0 Main (4:2:0 or monochrome, 8/10-bit), 1 High (4:4:4), 2 Professional.
        public var profile: Int
        public var bitDepth: Int
        public var monochrome: Bool
        public var subsamplingX: Bool
        public var subsamplingY: Bool

        /// Reads an `av1C` payload (AV1-ISOBMFF §2.3): marker and version,
        /// then profile and level, then tier, depth and chroma flags.
        public init?(av1C data: Data) {
            let bytes = [UInt8](data.prefix(3))
            guard bytes.count == 3, bytes[0] == 0x81 else { return nil }
            profile = Int(bytes[1] >> 5)
            let highBitDepth = bytes[2] & 0x40 != 0
            let twelveBit = bytes[2] & 0x20 != 0
            bitDepth = highBitDepth ? (twelveBit ? 12 : 10) : 8
            monochrome = bytes[2] & 0x10 != 0
            subsamplingX = bytes[2] & 0x08 != 0
            subsamplingY = bytes[2] & 0x04 != 0
        }

        public init(profile: Int, bitDepth: Int, monochrome: Bool, subsamplingX: Bool, subsamplingY: Bool) {
            self.profile = profile
            self.bitDepth = bitDepth
            self.monochrome = monochrome
            self.subsamplingX = subsamplingX
            self.subsamplingY = subsamplingY
        }

        /// 4:2:0 colour at 8 or 10 bits: what the plane copies write.
        public var isDrawable: Bool {
            profile == 0 && !monochrome && subsamplingX && subsamplingY && (bitDepth == 8 || bitDepth == 10)
        }
    }

    /// Whether a stream of this shape and size can be drawn, given a usable
    /// library. A file without an `av1C` box is not guessed at.
    public static func accepts(shape: StreamShape?, width: Int, height: Int, libraryAvailable: Bool) -> Bool {
        guard libraryAvailable, let shape, shape.isDrawable, width > 0, height > 0 else { return false }
        return max(width, height) <= maximumLongSide && min(width, height) <= maximumShortSide
    }

    /// The static gate for one video track's format: AV1, a shape the
    /// converter handles, at most 4K, and libdav1d 1.4 or later loaded.
    /// Loads the library on first use.
    public static func canDecode(_ format: CMFormatDescription) -> Bool {
        guard format.mediaSubType.rawValue == kCMVideoCodecType_AV1 else { return false }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        return accepts(
            shape: av1C(of: format).flatMap(StreamShape.init(av1C:)),
            width: Int(dimensions.width), height: Int(dimensions.height),
            libraryAvailable: Dav1dLibrary.isAvailable
        )
    }

    static func av1C(of format: CMFormatDescription) -> Data? {
        let extensions = CMFormatDescriptionGetExtensions(format) as? [CFString: Any]
        let atoms = extensions?[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [String: Any]
        return atoms?["av1C"] as? Data
    }
}
#endif
