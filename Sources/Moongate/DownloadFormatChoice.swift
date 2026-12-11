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

    init(outputFormat: OutputFormat, quality: String) {
        self.init(
            outputFormat: outputFormat,
            isAutomatic: !DownloadResolution.preferredCodecs(in: quality).isEmpty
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
    var formatChoice: DownloadFormatChoice {
        DownloadFormatChoice(
            outputFormat: outputFormat.flatMap(OutputFormat.init(rawValue:)) ?? .original,
            quality: quality ?? ""
        )
    }

    /// nil when the task asks for one exact format instead of a resolution.
    var resolutionChoice: DownloadResolution? {
        guard let quality, !quality.isEmpty else { return .best }
        return DownloadResolution(identifier: quality)
    }

    /// The output format and quality for new choices, worked out from this
    /// unedited configuration. Going back to the first choices therefore gives
    /// back exactly what was there, whatever was tried in between.
    ///
    /// A finished video whose format alone changes is converted from the file
    /// on disk and keeps its quality: another one means another download.
    func choosing(
        format: DownloadFormatChoice,
        resolution: DownloadResolution?,
        isFinished: Bool
    ) -> (outputFormat: String?, quality: String?) {
        let keepsResolution = resolution == resolutionChoice
        if keepsResolution, format == formatChoice { return (outputFormat, quality) }
        let output = format.outputFormat.rawValue
        if let resolution = keepsResolution ? resolutionChoice : resolution {
            let convertsFileOnDisk = isFinished && keepsResolution && format.outputFormat != .original
            return (output, convertsFileOnDisk ? quality : resolution.identifier(preferring: format.preferredCodecs))
        }
        guard format == .automatic else { return (output, quality) }
        return (output, exactFormatLimit.identifier(preferring: format.preferredCodecs))
    }

    /// The limit that stands for an exact format, so "Automatic" does not turn
    /// a 1080p video into a 4K download.
    private var exactFormatLimit: DownloadResolution {
        guard let height = quality?.firstMatch(of: #/\[height=(\d+)\]/#).flatMap({ Int($0.1) }) else { return .best }
        return DownloadResolution.allCases.reversed().first { $0.maximumHeight ?? .max >= height } ?? .best
    }
}
