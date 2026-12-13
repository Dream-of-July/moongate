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

    /// Codecs the system player shows on a Mac, smallest files first. "Automatic"
    /// asks for these, in this order, within one resolution.
    public static func playable(decodesAV1: Bool) -> [VideoCodecFamily] {
        decodesAV1 ? [.av1, .hevc, .h264] : [.hevc, .h264]
    }

    /// `playable(decodesAV1:)` for this Mac.
    public static let playableOnThisMac = playable(decodesAV1: Transcoder.hardwareDecodes("av1"))
}

/// The highest resolution to download.
///
/// A task carries and the library stores `identifier`, which says what was
/// chosen. How yt-dlp is asked for it is worked out only when downloading, so
/// the rules can improve without touching saved tasks.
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
    /// lower one: the selector walks the common sizes from the top, and at each
    /// one tries the codecs in order, then any other codec. Two sizes between
    /// the same steps would be treated as one, so the steps are close together.
    ///
    /// At 2K and 4K (short side of at least 1440) H.265 comes first whenever it
    /// is preferred at all, even ahead of AV1: there H.265 is what plays well
    /// everywhere, and a 2K/4K file this Mac cannot decode is converted to H.265
    /// after downloading anyway (see `PlaybackConversion`).
    func selector(preferring codecs: [VideoCodecFamily] = []) -> String {
        guard !codecs.isEmpty else { return plainSelector }
        var branches: [String] = []
        // `upper`: the most the band allows of the side that can be the short
        // one; nil when unbounded.
        func add(_ range: String, upper: Int?) {
            var filters = codecs.map(\.selectorFilter) + [""]
            if codecs.first != .hevc, codecs.contains(.hevc),
               (upper ?? .max) >= PlaybackConversion.minimumShortSide {
                filters.insert(Self.largeShortSide + VideoCodecFamily.hevc.selectorFilter, at: 0)
            }
            for filter in filters {
                branches.append(Self.branch(range + filter))
            }
        }
        if let limit = maximumHeight {
            // Portrait videos taller than the limit, by width. Shorter ones are
            // met below by height.
            var widest = limit
            for narrower in Self.steps where narrower < limit {
                add("[width<=\(widest)][width>\(narrower)][height>\(limit)]", upper: widest)
                widest = narrower
            }
            add("[width<=\(widest)][height>\(limit)]", upper: widest)
        }
        let steps = Self.steps.filter { $0 < maximumHeight ?? .max }
        var upper = maximumHeight
        for lower in steps {
            add((upper.map { "[height<=\($0)]" } ?? "") + "[height>\(lower)]", upper: upper)
            upper = lower
        }
        add("[height<=\(upper ?? 0)]", upper: upper ?? 0)
        branches.append(plainSelector)
        return branches.joined(separator: "/")
    }

    /// The stored form of a choice: "best", "1080p" or "1080p[hevc,h264]".
    public func identifier(preferring codecs: [VideoCodecFamily] = []) -> String {
        codecs.isEmpty ? rawValue : "\(rawValue)[\(codecs.map(\.rawValue).joined(separator: ","))]"
    }

    /// Reads a stored choice, including the two limits earlier versions saved
    /// as yt-dlp selectors. Anything else, such as one exact format, is nil.
    public init?(identifier: String) {
        guard let choice = Self.choice(identifier) else { return nil }
        self = choice.resolution
    }

    /// The codecs a stored choice prefers; empty when it states no preference.
    public static func preferredCodecs(in identifier: String) -> [VideoCodecFamily] {
        choice(identifier)?.codecs ?? []
    }

    /// What to hand to yt-dlp for a task's format. Exact formats pass through.
    static func ytDlpSelector(for formatID: String) -> String {
        guard let choice = choice(formatID) else { return formatID }
        return choice.resolution.selector(preferring: choice.codecs)
    }

    private static func choice(_ identifier: String) -> (resolution: Self, codecs: [VideoCodecFamily])? {
        switch identifier {
        case "bv*[height<=1080]+ba/b[height<=1080]": return (.upTo1080p, [])
        case "bv*[height<=720]+ba/b[height<=720]": return (.upTo720p, [])
        default: break
        }
        let parts = identifier.split(separator: "[", maxSplits: 1, omittingEmptySubsequences: false)
        guard let name = parts.first, let resolution = Self(rawValue: String(name)) else { return nil }
        guard parts.count == 2 else { return (resolution, []) }
        // "best[height<=720]" is a yt-dlp selector, not a stored choice.
        guard identifier.hasSuffix("]"),
              parts[1].dropLast().allSatisfy({ $0 == "," || ($0.isASCII && ($0.isLetter || $0.isNumber)) }) else {
            return nil
        }
        // An unknown codec from a later version is skipped, not fatal.
        let codecs = parts[1].dropLast().split(separator: ",").compactMap { VideoCodecFamily(rawValue: String($0)) }
        return (resolution, codecs)
    }

    private var plainSelector: String {
        // yt-dlp's own "best" means the best file that already holds picture and
        // sound, which on YouTube is 360p.
        guard let limit = maximumHeight else { return "bv*+ba/b" }
        return [
            // A portrait video is named by its width: 1080 × 1920 is 1080p.
            Self.branch("[width<=\(limit)][height>\(limit)]"),
            // "?" also takes a file whose height the site does not state.
            Self.branch("[height<=?\(limit)]"),
            // Only larger versions exist: the smallest of them beats failing.
            "wv*+ba/w",
        ].joined(separator: "/")
    }

    /// Both sides at least 1440 (yt-dlp compares whole pixels): 2K and up,
    /// landscape or portrait.
    private static let largeShortSide = "[width>\(PlaybackConversion.minimumShortSide - 1)][height>\(PlaybackConversion.minimumShortSide - 1)]"

    /// The limit that stands for one exact tier ("…[height=2160]…"), so a task
    /// that asked for one size is not turned into a larger download. nil when
    /// the format names no height.
    public static func limit(forExactFormat formatID: String) -> DownloadResolution? {
        guard let height = height(inExactFormat: formatID) else { return nil }
        return allCases.reversed().first { $0.maximumHeight ?? .max >= height } ?? .best
    }

    /// The height one exact tier names ("…[height=2160]…"); nil when it names none.
    public static func height(inExactFormat formatID: String) -> Int? {
        formatID.firstMatch(of: #/\[height=(\d+)\]/#).flatMap { Int($0.1) }
    }

    private static func branch(_ filters: String) -> String {
        "bv*\(filters)+ba/b\(filters)"
    }

    /// Widths and heights of common landscape and portrait sizes. yt-dlp reads
    /// alternatives recursively and gives up at about 330, so add with care.
    private static let steps = [
        3840, 2560, 2160, 1920, 1440, 1280, 1080, 1024, 960, 854,
        720, 640, 576, 540, 480, 360, 320, 240,
    ]
}
