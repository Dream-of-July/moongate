import AppKit
import AVFoundation

/// Whether the built-in player can show a saved video. The file extension
/// alone cannot tell: an MP4 may hold AV1, which many Macs cannot decode, and
/// the player would then play the sound over an empty picture.
enum EmbeddedPlayback: Equatable, Sendable {
    /// No video, or a container the built-in player does not open.
    case unavailable
    /// The file is still being examined.
    case checking
    case supported
    /// The picture cannot be decoded here. The codec is nil when unknown.
    case undecodable(codec: String?)

    /// Only a picture that certainly cannot be decoded is kept from the player.
    /// A file that cannot be read may be readable a moment later (a network
    /// volume, a cloud file), so it still goes there and fails there.
    ///
    /// Other containers (WebM, MKV, …) are opened only when the file itself
    /// says the system can play it; otherwise they go to the default app.
    static func examine(_ url: URL) async -> EmbeddedPlayback {
        let asset = AVURLAsset(url: url)
        if !knownContainers.contains(url.pathExtension.lowercased()) {
            guard (try? await asset.load(.isPlayable)) == true else { return .unavailable }
        }
        guard let tracks = try? await asset.loadTracks(withMediaType: .video) else {
            return .supported
        }
        for track in tracks {
            guard let (isDecodable, formats) = try? await track.load(.isDecodable, .formatDescriptions) else {
                continue
            }
            if !isDecodable {
                return .undecodable(codec: formats.first.flatMap { codecName($0.mediaSubType.rawValue) })
            }
        }
        return .supported
    }

    /// Containers the built-in player opens. A file of this kind that cannot
    /// be read right now is still given to the player (see `examine`).
    static let knownContainers: Set<String> = ["mp4", "mov", "m4v"]

    /// H.265 can be labelled two ways, and the system player opens only "hvc1".
    /// A "hev1" file holds the same picture and only needs its label changed.
    static func needsHEVCRelabel(_ url: URL) async -> Bool {
        guard url.pathExtension.lowercased() == "mp4",
              let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let formats = try? await track.load(.formatDescriptions) else {
            return false
        }
        return formats.contains { $0.mediaSubType.rawValue == 0x6865_7631 } // hev1
    }

    static func codecName(_ code: FourCharCode) -> String? {
        switch code {
        case 0x6176_3031: return "AV1" // av01
        case 0x7670_3039: return "VP9" // vp09
        case 0x7670_3038: return "VP8" // vp08
        default: return nil
        }
    }
}

/// One state of a file on disk, so a replaced file is examined again.
struct PlaybackFileIdentity: Hashable {
    let path: String
    let size: Int?
    let modifiedAt: Date?

    init(_ url: URL) {
        // A fresh URL: resource values are cached on the instance.
        let values = try? URL(fileURLWithPath: url.path)
            .resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        path = url.path
        size = values?.fileSize
        modifiedAt = values?.contentModificationDate
    }
}

/// An app that may show a video the system decoders cannot.
struct ExternalPlayer: Identifiable, Equatable {
    let url: URL
    let name: String
    var id: URL { url }

    @MainActor
    static func available(for video: URL) -> [ExternalPlayer] {
        NSWorkspace.shared.urlsForApplications(toOpen: video)
            .filter { canHelp(bundleIdentifier: Bundle(url: $0)?.bundleIdentifier) }
            .map { app in
                let name = FileManager.default.displayName(atPath: app.path)
                return ExternalPlayer(url: app, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
            }
    }

    /// Apple's own apps use the same decoders, so they would fail the same way.
    static func canHelp(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return !bundleIdentifier.hasPrefix("com.apple.") && bundleIdentifier != Bundle.main.bundleIdentifier
    }
}
