import Foundation

/// Removes secrets and personal paths from multi-line tool output (yt-dlp,
/// ffmpeg, whisper.cpp stderr) before it is written to a log or a diagnostics
/// file.
///
/// It works line by line and never needs the original text again, so the
/// result is safe to keep. It is stricter than
/// `LinkFailureClassifier.sanitizedReason`, which only handles the first line
/// and is a display helper of the public library.
///
/// Rules, in the order they run on each line:
/// 1. Known secret values (for example the saved API tokens) are masked.
/// 2. Netscape cookie-file lines (7 tab-separated columns) are dropped.
/// 3. `Cookie:`, `Set-Cookie:`, `Authorization:`, `Proxy-Authorization:`
///    headers keep their name; everything after it becomes `[redacted]`.
/// 4. URLs: `user:pass@` becomes `[cred]@`, the query and fragment are
///    removed, and signed media hosts (googlevideo, bilivideo) keep only
///    `scheme://host/[signed]`. Relative URLs (`/videoplayback?…`) lose their
///    query and fragment too, and become `/[signed]` on a line that names a
///    signed host.
/// 5. `Bearer <token>` and `sk-…` API keys become `[token]`.
/// 6. Credential-looking `key=value` / `key: value` pairs keep the key only,
///    quoted values and compound keys (`client_secret`, `x-api-key`) included.
/// 7. `--password` / `--username` style command-line values are masked.
/// 8. The home directory becomes `~`; absolute local paths keep only the last
///    component.
/// 9. Long opaque fragments (32+ characters with a digit) become `[token]`.
public struct DiagnosticRedactor: Sendable {
    public static let redactedMarker = "[redacted]"
    public static let tokenMarker = "[token]"

    private let homeDirectory: String
    private let knownSecrets: [String]

    /// - Parameters:
    ///   - homeDirectory: replaced by `~`. Injected by tests.
    ///   - knownSecrets: exact values that must never appear in the output.
    ///     Values shorter than 4 characters are ignored, so that a blank or
    ///     trivial setting cannot mask ordinary text.
    public init(homeDirectory: String = NSHomeDirectory(), knownSecrets: [String] = []) {
        var home = homeDirectory
        while home.count > 1, home.hasSuffix("/") { home.removeLast() }
        self.homeDirectory = home
        self.knownSecrets = knownSecrets
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 4 }
            .sorted { $0.count > $1.count }
    }

    /// The same rules with more exact values to mask, for example the
    /// credentials the app holds at the moment a line is logged.
    public func addingKnownSecrets(_ more: [String]) -> DiagnosticRedactor {
        guard !more.isEmpty else { return self }
        return DiagnosticRedactor(homeDirectory: homeDirectory, knownSecrets: knownSecrets + more)
    }

    /// Redacts every line. Dropped lines leave no empty line behind.
    public func redact(_ text: String) -> String {
        var output: [String] = []
        text.enumerateLines { line, _ in
            if let redacted = redactLine(line) { output.append(redacted) }
        }
        return output.joined(separator: "\n")
    }

    /// One line, or nil when the whole line must be dropped.
    public func redactLine(_ rawLine: String) -> String? {
        var line = maskKnownSecrets(in: rawLine)
        if Self.isNetscapeCookieLine(line) { return nil }
        line = Self.redactHeaders(in: line)
        line = Self.redactURLs(in: line)
        line = Self.redactRelativeURLs(in: line)
        line = Self.apply(Self.bearer, to: line, template: "Bearer \(Self.tokenMarker)")
        line = Self.apply(Self.openAIKey, to: line, template: Self.tokenMarker)
        line = Self.apply(Self.credentialPair, to: line, template: "$1$2$3\(Self.redactedMarker)$3")
        line = Self.apply(Self.credentialFlag, to: line, template: "$1$2\(Self.redactedMarker)$3")
        line = redactPaths(in: line)
        line = Self.redactOpaqueFragments(in: line)
        return maskKnownSecrets(in: line)
    }

    // MARK: - Rules

    private func maskKnownSecrets(in line: String) -> String {
        var line = line
        for secret in knownSecrets where line.contains(secret) {
            line = line.replacingOccurrences(of: secret, with: Self.redactedMarker)
        }
        return line
    }

    /// `domain \t flag \t path \t secure \t expiry \t name \t value`, as written
    /// by browsers and `--cookies`. `#HttpOnly_` prefixed lines included.
    static func isNetscapeCookieLine(_ line: String) -> Bool {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count >= 7 else { return false }
        let flag = fields[1].uppercased()
        let secure = fields[3].uppercased()
        let booleans: Set<String> = ["TRUE", "FALSE"]
        return booleans.contains(flag) && booleans.contains(secure)
            && Int64(fields[4].trimmingCharacters(in: .whitespaces)) != nil
    }

    private static let header = regex(
        #"(?<![\w-])(set-cookie|proxy-authorization|authorization|cookie)(['"]?\s*:\s*)\S.*$"#,
        caseInsensitive: true
    )

    static func redactHeaders(in line: String) -> String {
        apply(header, to: line, template: "$1$2\(redactedMarker)")
    }

    private static let url = regex(#"\b([a-z][a-z0-9+.-]*)://([^\s/?#'"<>]+)([^\s?#'"<>]*)(?:[?#][^\s'"<>)\]]*)?"#, caseInsensitive: true)

    /// Hosts that put a signature in the path or the query of every media URL.
    private static let signedHostSuffixes = ["googlevideo.com", "bilivideo.com", "bilivideo.cn"]

    static func redactURLs(in line: String) -> String {
        let ns = line as NSString
        let matches = url.matches(in: line, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return line }
        var result = ""
        var cursor = 0
        for match in matches {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let scheme = ns.substring(with: match.range(at: 1))
            var authority = ns.substring(with: match.range(at: 2))
            let path = ns.substring(with: match.range(at: 3))
            if let at = authority.lastIndex(of: "@") {
                authority = "[cred]" + authority[at...]
            }
            let host = authority
                .split(separator: "@").last.map(String.init)?
                .split(separator: ":").first.map { $0.lowercased() } ?? ""
            if signedHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
                result += "\(scheme)://\(authority)/[signed]"
            } else {
                result += "\(scheme)://\(authority)\(path)"
            }
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    /// A path without a scheme that carries a query or fragment, as urllib3 prints it:
    /// `Max retries exceeded with url: /videoplayback?expire=…&ip=…&sig=…`.
    /// `//` is excluded so the rest of an absolute URL is never taken for one.
    private static let relativeURL = regex(
        #"(^|[\s(=:'"])(/(?!/)[^\s?#'"<>]*)[?#][^\s'"<>)\]]+"#,
        caseInsensitive: false
    )
    /// Any relative path, used only on lines that name a signed media host.
    private static let relativePath = regex(#"(^|[\s(=:'"])/(?!/)[^\s'"<>)\]]+"#, caseInsensitive: false)

    /// Absolute URLs are handled by `redactURLs`. A relative URL loses its query and
    /// fragment; on a line that names a signed host (`host='rr3---sn-x.googlevideo.com'`)
    /// it becomes `/[signed]`, because those paths carry the signature too.
    static func redactRelativeURLs(in line: String) -> String {
        let lower = line.lowercased()
        if signedHostSuffixes.contains(where: { lower.contains($0) }) {
            return apply(relativePath, to: line, template: "$1/[signed]")
        }
        return apply(relativeURL, to: line, template: "$1$2")
    }

    private static let bearer = regex(#"\bBearer\s+[^\s'",;]+"#, caseInsensitive: true)
    private static let openAIKey = regex(#"\bsk-[A-Za-z0-9_-]{16,}"#, caseInsensitive: false)

    /// Keys ending in a secret word (`client_secret`, `x-api-key`, `po_token`, `lsig`,
    /// `csrf_token`) and a few exact keys that identify the user or sign a media URL
    /// (`ip`, bilibili's `oi` and `mid`, `expire`, `deadline`, `trid`). A value may be
    /// quoted, as in a Python repr or JSON (`'password': 'hunter22'`); the quotes stay.
    private static let credentialPair = regex(
        #"(?<![A-Za-z0-9_-])((?:[A-Za-z0-9_-]*(?:token|api[_-]?key|access_key|key|secret|password|passwd|signature|sig|csrf|bili_jct|sessdata))|policy|expires?|deadline|trid|sid|ip|oi|mid|x-amz-[a-z-]+)(['"]?\s*[=:]\s*)(?:(['"])(?!\[redacted\])[^'"]*\3|(?!\[redacted\])[^\s,;&'"]+)"#,
        caseInsensitive: true
    )

    private static let credentialFlag = regex(
        #"(--(?:password|video-password|ap-password|username|ap-username|twofactor))(['"]?[\s=,]+['"]?)[^\s'",]+(['"]?)"#,
        caseInsensitive: true
    )

    private static let absolutePath = regex(
        #"(?<![\w:/.~])(?:~|/(?:Users|home|private|var|tmp|opt|usr|Applications|Library|Volumes))(?:/[^\s/'":]+)*/([^\s/'":]+)"#,
        caseInsensitive: false
    )
    private static let windowsPath = regex(#"\b[A-Za-z]:\\(?:[^\s\\'":]+\\)*([^\s\\'":]+)"#, caseInsensitive: false)

    private func redactPaths(in line: String) -> String {
        var line = line
        if homeDirectory.count > 1 {
            line = line.replacingOccurrences(of: homeDirectory, with: "~")
        }
        line = Self.apply(Self.absolutePath, to: line, template: "$1")
        return Self.apply(Self.windowsPath, to: line, template: "$1")
    }

    private static let opaqueFragment = regex(#"[A-Za-z0-9+=_-]{32,}"#, caseInsensitive: false)

    /// Session ids, hex digests and base64 blobs. A digit is required so that
    /// long plain words are kept. `/` is not part of a fragment, so URL paths
    /// such as `/api/v1/items/12345/details` survive.
    static func redactOpaqueFragments(in line: String) -> String {
        let ns = line as NSString
        let matches = opaqueFragment.matches(in: line, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return line }
        var result = ""
        var cursor = 0
        for match in matches {
            let fragment = ns.substring(with: match.range)
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let hasDigit = fragment.contains(where: \.isNumber)
            let hasLetter = fragment.contains(where: \.isLetter)
            result += hasDigit && hasLetter ? tokenMarker : fragment
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    // MARK: - Regex helpers

    private static func regex(_ pattern: String, caseInsensitive: Bool) -> NSRegularExpression {
        // The patterns are constants; a typo must fail the tests, not ship silently.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }

    private static func apply(_ regex: NSRegularExpression, to line: String, template: String) -> String {
        regex.stringByReplacingMatches(
            in: line,
            range: NSRange(location: 0, length: (line as NSString).length),
            withTemplate: template
        )
    }
}
