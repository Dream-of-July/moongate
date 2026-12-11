import CoreMedia
import MoongateCore
import VideoToolbox

/// The format a person picks for a download. "Automatic" is not a conversion:
/// it asks the site for a version this Mac can play, at the same resolution.
enum DownloadFormatChoice: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case original
    case mp4H264
    case mp4H265
    case mkv

    var id: String { rawValue }

    init(outputFormat: OutputFormat, isAutomatic: Bool) {
        switch outputFormat {
        case .original: self = isAutomatic ? .automatic : .original
        case .mp4H264: self = .mp4H264
        case .mp4H265: self = .mp4H265
        case .mkv: self = .mkv
        }
    }

    init(outputFormat: OutputFormat, selector: String) {
        self.init(
            outputFormat: outputFormat,
            isAutomatic: !DownloadResolution.preferredCodecs(in: selector).isEmpty
        )
    }

    var outputFormat: OutputFormat {
        switch self {
        case .automatic, .original: .original
        case .mp4H264: .mp4H264
        case .mp4H265: .mp4H265
        case .mkv: .mkv
        }
    }

    /// What to ask the site for. A version already in the wanted format only
    /// needs a new container, not a conversion.
    var preferredCodecs: [VideoCodecFamily] {
        switch self {
        case .automatic: Self.playableCodecs
        case .mp4H264: [.h264]
        case .mp4H265: [.hevc]
        case .original, .mkv: []
        }
    }

    /// Codecs the system player shows on this Mac, smallest files first.
    static let playableCodecs = playableCodecs(
        decodesAV1: VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
    )

    static func playableCodecs(decodesAV1: Bool) -> [VideoCodecFamily] {
        decodesAV1 ? [.av1, .hevc, .h264] : [.hevc, .h264]
    }

    var localizationKey: String {
        switch self {
        case .automatic: L.Download.outputAutomatic
        case .original: L.Download.outputOriginal
        case .mp4H264: L.Download.outputMP4H264
        case .mp4H265: L.Download.outputMP4H265
        case .mkv: L.Download.outputMKV
        }
    }
}

extension DownloadResolution {
    var localizationKey: String {
        switch self {
        case .best: L.Download.qualityBestAvailable
        case .upTo2160p: L.Download.quality2160p
        case .upTo1440p: L.Download.quality1440p
        case .upTo1080p: L.Download.quality1080p
        case .upTo720p: L.Download.quality720p
        }
    }
}

extension AppSettings {
    /// The format new downloads start with.
    var defaultDownloadFormat: DownloadFormatChoice {
        get {
            DownloadFormatChoice(
                outputFormat: lastOutputFormat ?? .original,
                isAutomatic: downloadPrefersPlayableFormat
            )
        }
        set {
            lastOutputFormat = newValue.outputFormat
            downloadPrefersPlayableFormat = newValue != .original
        }
    }
}

extension LibraryProcessingConfiguration {
    /// Changing only the format of a finished video converts the file that is
    /// there. The selector changes only when "Automatic" comes or goes, which
    /// means another version has to be downloaded.
    var formatChoice: DownloadFormatChoice {
        get {
            DownloadFormatChoice(
                outputFormat: outputFormat.flatMap(OutputFormat.init(rawValue:)) ?? .original,
                selector: quality ?? ""
            )
        }
        set {
            outputFormat = newValue.outputFormat.rawValue
            let resolution = quality.flatMap(DownloadResolution.init(selector:))
            switch newValue {
            case .automatic:
                quality = (resolution ?? .best).selector(preferring: newValue.preferredCodecs)
            case .original:
                if let quality, let resolution,
                   !DownloadResolution.preferredCodecs(in: quality).isEmpty {
                    self.quality = resolution.selector()
                }
            case .mp4H264, .mp4H265, .mkv:
                break
            }
        }
    }

    mutating func setResolution(_ resolution: DownloadResolution) {
        quality = resolution.selector(
            preferring: DownloadResolution.preferredCodecs(in: quality ?? "")
        )
    }
}
