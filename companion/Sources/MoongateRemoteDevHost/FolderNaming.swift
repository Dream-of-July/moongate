import Foundation
import MoongateRemoteCore

/// How Moongate names its outputs, so a folder can be read as a library.
/// Only file names are used; nothing is opened here.
public enum FolderNaming {
    public static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm"]
    static let burnedMarkers = ["（字幕版）", " (subtitled)"]

    public struct VideoName: Equatable {
        /// The stem shared by the original and its sidecars, e.g.
        /// "Title [1LRvMRC_pfY]".
        public var base: String
        public var role: RemoteFile.Role
    }

    /// "Title [id]（字幕版）-HD 720p.mov" → base "Title [id]", burned.
    public static func video(_ fileName: String) -> VideoName? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard videoExtensions.contains(ext) else { return nil }
        let stem = (fileName as NSString).deletingPathExtension
        for marker in burnedMarkers {
            if let range = stem.range(of: marker) {
                return VideoName(base: String(stem[..<range.lowerBound]), role: .burned)
            }
        }
        return VideoName(base: stem, role: .original)
    }

    public enum SidecarKind: Equatable {
        case subtitleDocument, srt, screenText
    }

    public struct Sidecar: Equatable {
        public var kind: SidecarKind
        /// Language codes after the base, e.g. ["local-asr", "ja", "zh-Hans"].
        public var languageParts: [String]

        /// The speech language, when the name says it.
        public var originalLanguage: String? {
            let codes = languageParts.filter { $0 != "local-asr" && $0 != "cloud-asr" }
            switch kind {
            case .srt: return codes.first
            case .subtitleDocument, .screenText: return codes.count >= 2 ? codes[codes.count - 2] : nil
            }
        }

        public var targetLanguage: String? {
            let codes = languageParts.filter { $0 != "local-asr" && $0 != "cloud-asr" }
            switch kind {
            case .srt: return codes.count >= 2 ? codes.last : nil
            case .subtitleDocument, .screenText: return codes.last
            }
        }
    }

    /// Whether `fileName` belongs to the video with `base`, and as what.
    public static func sidecar(_ fileName: String, base: String) -> Sidecar? {
        guard fileName.hasPrefix(base + ".") else { return nil }
        var rest = String(fileName.dropFirst(base.count + 1))
        let kind: SidecarKind
        if rest.hasSuffix(".subtitles.json") {
            kind = .subtitleDocument; rest.removeLast(".subtitles.json".count)
        } else if rest.hasSuffix(".screen.json") {
            kind = .screenText; rest.removeLast(".screen.json".count)
        } else if rest.lowercased().hasSuffix(".srt") {
            kind = .srt; rest.removeLast(4)
        } else {
            return nil
        }
        let parts = rest.split(separator: ".").map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ $0.count <= 16 && !$0.contains(" ") }) else { return nil }
        return Sidecar(kind: kind, languageParts: parts)
    }

    /// "Title [1LRvMRC_pfY]" → ("Title", "YouTube").
    public static func titleAndSite(_ base: String) -> (title: String, site: String?) {
        guard base.hasSuffix("]"), let open = base.lastIndex(of: "[") else { return (base, nil) }
        let id = base[base.index(after: open)..<base.index(before: base.endIndex)]
        let title = base[..<open].trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return (base, nil) }
        if id.hasPrefix("BV") || id.hasPrefix("av") { return (title, "Bilibili") }
        if id.count == 11 { return (title, "YouTube") }
        return (title, nil)
    }
}
