import Foundation

/// When the home page's featured video moves: a silent preview of the video
/// itself on the page in front, then the next page. Pure rules, so the phone
/// and its tests agree.
public enum HeroPreviewPolicy {
    /// How long a page rests on its picture before the video starts.
    public static let delay: Double = 1.5
    /// How long the video plays before the page settles on its picture again.
    public static let length: Double = 30
    /// How long a page stays when it does not move, before the next one.
    public static let stillDwell: Double = 8

    public struct Conditions: Equatable, Sendable {
        /// The page is the one in front.
        public var isCurrentPage: Bool
        public var isOnline: Bool
        /// The phone reaches the Mac straight, on Wi-Fi or inside this
        /// network: a preview never spends mobile data or a relay.
        public var isOnLocalNetwork: Bool
        /// The phone can play one of the video's files.
        public var canPlay: Bool
        public var isLowPower: Bool
        public var reducesMotion: Bool
        /// A video is open, or waits in the bar above the tabs.
        public var isPlayingSomething: Bool
        /// The app is in front.
        public var isActive: Bool

        public init(
            isCurrentPage: Bool, isOnline: Bool, isOnLocalNetwork: Bool, canPlay: Bool,
            isLowPower: Bool, reducesMotion: Bool, isPlayingSomething: Bool, isActive: Bool
        ) {
            self.isCurrentPage = isCurrentPage
            self.isOnline = isOnline
            self.isOnLocalNetwork = isOnLocalNetwork
            self.canPlay = canPlay
            self.isLowPower = isLowPower
            self.reducesMotion = reducesMotion
            self.isPlayingSomething = isPlayingSomething
            self.isActive = isActive
        }
    }

    public static func plays(_ c: Conditions) -> Bool {
        c.isCurrentPage && c.isOnline && c.isOnLocalNetwork && c.canPlay
            && !c.isLowPower && !c.reducesMotion && !c.isPlayingSomething && c.isActive
    }

    /// The pages turn by themselves only while nobody has touched them this
    /// visit, nothing plays, motion is welcome and VoiceOver is off: a page
    /// never slides away from someone reading or listening to it.
    public static func advances(touched: Bool, reducesMotion: Bool, voiceOver: Bool, isPlayingSomething: Bool, pages: Int) -> Bool {
        pages > 1 && !touched && !reducesMotion && !voiceOver && !isPlayingSomething
    }

    /// Where the preview starts: where watching would pick up, else a sixth
    /// of the way in, past most openings; a short video from its start.
    public static func startTime(resume: Double?, duration: Double) -> Double {
        if let resume, resume > 0, duration <= 0 || resume < duration - length { return resume }
        guard duration > 120 else { return 0 }
        return (duration / 6).rounded()
    }

    /// "192.168.1.20:53167", "[fe80::1%en0]:5000", "127.0.0.1:4433": an
    /// address inside this network or on this device. Anything else,
    /// a relay's URL included, is not.
    public static func isLocalAddress(_ remote: String) -> Bool {
        var host = remote.trimmingCharacters(in: .whitespaces)
        if host.hasPrefix("["), let end = host.firstIndex(of: "]") {
            host = String(host[host.index(after: host.startIndex)..<end])
        } else if host.filter({ $0 == ":" }).count == 1, let colon = host.firstIndex(of: ":") {
            host = String(host[..<colon])
        }
        if let zone = host.firstIndex(of: "%") { host = String(host[..<zone]) }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4 {
            let octets = parts.compactMap { UInt8($0) }
            guard octets.count == 4 else { return false }
            switch (octets[0], octets[1]) {
            case (10, _), (127, _), (192, 168), (169, 254): return true
            case (172, let b): return (16...31).contains(b)
            default: return false
            }
        }
        let lower = host.lowercased()
        guard lower.contains(":"), lower.allSatisfy({ $0.isHexDigit || $0 == ":" }) else { return false }
        if lower == "::1" { return true }
        // fe80::/10 on this link, fc00::/7 private.
        return lower.hasPrefix("fe8") || lower.hasPrefix("fe9") || lower.hasPrefix("fea") || lower.hasPrefix("feb")
            || lower.hasPrefix("fc") || lower.hasPrefix("fd")
    }
}
