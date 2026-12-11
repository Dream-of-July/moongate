import Foundation

/// Why a pasted link could not be turned into a running download. The kind
/// decides which recovery action the UI offers; it is never shown verbatim.
public enum LinkFailureKind: String, Equatable, Sendable, CaseIterable {
    /// The site wants a signed-in or verified browser session.
    case loginRequired
    /// A download component (downloader, media tool, script runtime) is not installed.
    case componentMissing
    /// The downloader reported an extractor problem that an update usually fixes.
    case componentOutdated
    /// The network, proxy, or TLS connection failed.
    case network
    /// The link does not point at a video the downloader can handle.
    case unsupported
    /// Anything else. The sanitized reason is shown as-is.
    case other
}

/// Pure text helpers for the new-download flow: classify a downloader
/// diagnostic and turn it into a single line that is safe to show.
///
/// Typed errors (login required, binary not found) are mapped by the caller;
/// this type only looks at the remaining free-form diagnostics.
public enum LinkFailureClassifier {
    private static let unsupportedMarkers: [String] = [
        "unsupported url",
        "is not a valid url",
        "no suitable extractor",
        "no video formats found",
        "no media found",
        // DRM streams: no component install or update can fix them. Engine.drmProtectedMessage
        // already replaced the raw lines with localized copy.
        "this video is drm protected", "有 drm 保护", "有 drm 保護",
    ]

    private static let missingComponentMarkers: [String] = [
        "no supported javascript runtime",
        "javascript runtime could not be found",
        "js runtime could not be found",
        "ffmpeg not found",
        "ffprobe not found",
        "ffmpeg is not installed",
        // Engine.missingScriptRuntimeMessage already replaced the raw lines with localized copy.
        "install the download components", "安装下载组件", "安裝下載元件",
    ]

    private static let networkMarkers: [String] = [
        "timed out", "timeout", "connection reset", "connection refused",
        "connection aborted", "temporary failure in name resolution",
        "failed to establish a new connection", "network is unreachable",
        "unable to connect", "tunnel connection failed", "getaddrinfo",
        "name or service not known", "nodename nor servname", "no route to host",
        "urlopen error", "certificate verify failed", "ssl:", "sslerror", "ssl error",
        "proxy error", "proxyerror", "remote end closed connection",
        "the internet connection appears to be offline",
        // Engine.friendlyAnalyzeMessage already replaced the raw line with localized copy.
        "network connection", "网络连接", "網路連線",
    ]

    private static let outdatedMarkers: [String] = [
        "yt-dlp -u",
        "latest version",
        "please report this issue",
        "unable to extract",
        "nsig extraction failed",
        "signature extraction failed",
        "n challenge solving failed",
        "challenge solving failed",
        "only images are available",
        // Engine.outdatedDownloaderMessage already replaced the raw lines with localized copy.
        "update the download components", "更新下载组件", "更新下載元件",
        "failed to parse json",
        "failed to extract",
    ]

    /// Classifies a free-form diagnostic. Never returns `.loginRequired`:
    /// sign-in failures arrive as typed errors and are mapped by the caller.
    public static func classify(diagnostic: String) -> LinkFailureKind {
        let lower = diagnostic.lowercased()
        guard !lower.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .other }
        if unsupportedMarkers.contains(where: { lower.contains($0) }) { return .unsupported }
        if missingComponentMarkers.contains(where: { lower.contains($0) }) { return .componentMissing }
        if networkMarkers.contains(where: { lower.contains($0) }) { return .network }
        if outdatedMarkers.contains(where: { lower.contains($0) }) { return .componentOutdated }
        return .other
    }

    /// A single display line: first non-empty line, without the downloader's
    /// `ERROR:` prefix, URL query strings, credential-looking values or
    /// absolute local paths, capped to `limit` characters.
    public static func sanitizedReason(_ text: String, limit: Int = 160) -> String {
        let firstLine = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        var line = firstLine
        line = replacing(#"^(?:ERROR|WARNING):\s*"#, in: line, with: "", caseInsensitive: true)
        // URLs keep scheme, host and path; the query and fragment may carry tokens.
        line = replacing(#"(https?://[^\s?#]+)[?#]\S*"#, in: line, with: "$1", caseInsensitive: true)
        // key=value / key: value pairs that look like credentials.
        line = replacing(
            #"\b(cookies?|set-cookie|authorization|bearer|token|api[-_ ]?key|password|passwd|secret|sessdata|session[-_ ]?id|sid)\b(\s*[=:]\s*|\s+)\S+"#,
            in: line,
            with: "$1 …",
            caseInsensitive: true
        )
        // Absolute local paths: keep only the last component.
        line = replacing(
            #"(?<![\w:/.])(?:~|/(?:Users|home|private|var|tmp|opt|usr|Applications|Library|Volumes))(?:/[^\s/'":]+)*/([^\s/'":]+)"#,
            in: line,
            with: "$1",
            caseInsensitive: false
        )
        line = replacing(#"\b[A-Za-z]:\\(?:[^\s\\'":]+\\)*([^\s\\'":]+)"#, in: line, with: "$1", caseInsensitive: false)
        line = replacing(#"\s+"#, in: line, with: " ", caseInsensitive: false)
            .trimmingCharacters(in: .whitespaces)
        guard limit > 1, line.count > limit else { return line }
        return String(line.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The host a person recognises for a pasted link (`www.` removed). Falls
    /// back to a short prefix of the input when it is not a URL.
    public static func displayHost(for urlString: String) -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let host = URLComponents(string: trimmed)?.host?.lowercased(), !host.isEmpty {
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        return String(trimmed.prefix(40))
    }

    private static func replacing(
        _ pattern: String,
        in text: String,
        with template: String,
        caseInsensitive: Bool
    ) -> String {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
