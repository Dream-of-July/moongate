import Foundation

/// A family of video codecs, as named by yt-dlp.
public enum VideoCodecFamily: String, Sendable, Equatable, CaseIterable {
    case av1
    case hevc
    case h264

    fileprivate var selectorFilter: String {
        switch self {
        case .av1: "[vcodec~='^av0?1']"
        case .hevc: "[vcodec~='^(hev1|hvc1|hevc|h265)']"
        case .h264: "[vcodec~='^(avc|h264)']"
        }
    }
}

/// The highest resolution to download.
///
/// `selector` is what a task carries and the library stores, so every selector
/// made here can be read back with `init(selector:)`.
public enum DownloadResolution: String, Codable, Sendable, Equatable, CaseIterable, Identifiable {
    case best
    case upTo2160p = "2160p"
    case upTo1440p = "1440p"
    case upTo1080p = "1080p"
    case upTo720p = "720p"

    public var id: String { rawValue }

    public var maximumHeight: Int? {
        switch self {
        case .best: nil
        case .upTo2160p: 2160
        case .upTo1440p: 1440
        case .upTo1080p: 1080
        case .upTo720p: 720
        }
    }

    /// The yt-dlp selector for this resolution.
    ///
    /// Codecs are a preference within one resolution, never a reason to take a
    /// lower one: the selector walks the common resolutions from the top, and
    /// at each one tries the codecs in order, then any other codec.
    public func selector(preferring codecs: [VideoCodecFamily] = []) -> String {
        guard !codecs.isEmpty else { return plainSelector }
        var branches: [String] = []
        func add(_ range: String) {
            for filter in codecs.map(\.selectorFilter) + [""] {
                branches.append(Self.branch(range + filter))
            }
        }
        if let limit = maximumHeight {
            let next = Self.steps.first { $0 < limit && Self.shortSides.contains($0) } ?? 0
            add("[width<=\(limit)][width>\(next)][height>\(limit)]")
        }
        let steps = Self.steps.filter { $0 < maximumHeight ?? .max }
        var upper = maximumHeight
        for lower in steps {
            add((upper.map { "[height<=\($0)]" } ?? "") + "[height>\(lower)]")
            upper = lower
        }
        add("[height<=\(upper ?? 0)]")
        branches.append(maximumHeight == nil ? Self.anyVideo : plainSelector)
        return branches.joined(separator: "/")
    }

    /// Reads a selector made by `selector(preferring:)`, including those saved
    /// by earlier versions. Other selectors, such as one exact format, are nil.
    public init?(selector: String) {
        guard let match = Self.known[selector] else { return nil }
        self = match.resolution
    }

    /// The codecs a selector prefers; empty when it states no preference.
    public static func preferredCodecs(in selector: String) -> [VideoCodecFamily] {
        known[selector]?.codecs ?? []
    }

    /// yt-dlp's own default. Its "best" means the best file that already holds
    /// picture and sound, which on YouTube is 360p.
    public static let anyVideo = "bv*+ba/b"

    private var plainSelector: String {
        guard let limit = maximumHeight else { return "best" }
        return [
            // A portrait video is named by its width: 1080 × 1920 is 1080p.
            Self.branch("[width<=\(limit)][height>\(limit)]"),
            // "?" also takes a file whose height the site does not state.
            Self.branch("[height<=?\(limit)]"),
            // Only larger versions exist: the smallest of them beats failing.
            "wv*+ba/w",
        ].joined(separator: "/")
    }

    private static func branch(_ filters: String) -> String {
        "bv*\(filters)+ba/b\(filters)"
    }

    /// Heights of common landscape and portrait sizes.
    private static let steps = [2560, 2160, 1920, 1440, 1280, 1080, 854, 720, 480, 360, 240]
    private static let shortSides: Set<Int> = [1440, 1080, 720, 480]

    /// Every codec preference the app has used. A saved task may come from a
    /// Mac with other decoders.
    static let codecPreferences: [[VideoCodecFamily]] = [
        [], [.av1, .hevc, .h264], [.hevc, .h264], [.hevc], [.h264],
    ]

    private static let known: [String: (resolution: Self, codecs: [VideoCodecFamily])] = {
        var known: [String: (resolution: Self, codecs: [VideoCodecFamily])] = [anyVideo: (.best, [])]
        for resolution in allCases {
            if let limit = resolution.maximumHeight {
                known[branch("[height<=\(limit)]")] = (resolution, [])
            }
            for codecs in codecPreferences {
                known[resolution.selector(preferring: codecs)] = (resolution, codecs)
            }
        }
        return known
    }()
}
