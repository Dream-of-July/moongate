import Foundation

/// Allowlist rule for a GitHub Release asset URL:
/// `https://github.com/<owner>/<repository>/releases/download/<tag>/<asset>`.
///
/// Shared by the ASR runtime download manifest (case-insensitive owner/repo, any safe asset name)
/// and the managed yt-dlp/deno components (exact owner/repo, exact asset names).
public struct GitHubReleaseAssetURLRule: Equatable, Sendable {
    public static let host = "github.com"

    public let owner: String
    public let repository: String
    /// nil accepts any canonical asset name; otherwise only these exact names.
    public let allowedAssetNames: Set<String>?
    /// true: scheme, host, owner, repository and the `releases/download` segments must match
    /// byte for byte. false keeps the historical case-insensitive ASR manifest behaviour.
    public let isCaseSensitive: Bool

    public init(
        owner: String,
        repository: String,
        allowedAssetNames: Set<String>? = nil,
        isCaseSensitive: Bool = true
    ) {
        self.owner = owner
        self.repository = repository
        self.allowedAssetNames = allowedAssetNames
        self.isCaseSensitive = isCaseSensitive
    }

    public struct Match: Equatable, Sendable {
        public let tag: String
        public let assetName: String
    }

    /// The tag and asset name when `url` passes the rule; nil otherwise.
    public func match(_ url: URL) -> Match? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme,
              let host = components.host,
              equal(scheme, "https"),
              equal(host, Self.host),
              components.port == nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }
        let path = components.percentEncodedPath
        guard path.hasPrefix("/") else { return nil }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 6,
              parts.allSatisfy({ Self.isSafeReleasePathSegment($0) }),
              equal(String(parts[0]), owner),
              equal(String(parts[1]), repository),
              equal(String(parts[2]), "releases"),
              equal(String(parts[3]), "download") else {
            return nil
        }
        let assetName = String(parts[5])
        if let allowedAssetNames, !allowedAssetNames.contains(assetName) { return nil }
        return Match(tag: String(parts[4]), assetName: assetName)
    }

    public func accepts(_ url: URL) -> Bool { match(url) != nil }

    private func equal(_ lhs: String, _ rhs: String) -> Bool {
        isCaseSensitive ? lhs == rhs : lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    /// Release tags and asset names intentionally use a narrow, canonical ASCII subset.
    /// Rejecting all percent encodings avoids a server or intermediary normalizing `%2e%2e` /
    /// double-encoded traversal after this allowlist has accepted the URL.
    public static func isSafeReleasePathSegment<S: StringProtocol>(_ segment: S) -> Bool {
        guard !segment.isEmpty, segment != ".", segment != ".." else { return false }
        return segment.utf8.allSatisfy { byte in
            (48...57).contains(byte)        // 0-9
                || (65...90).contains(byte)  // A-Z
                || (97...122).contains(byte) // a-z
                || byte == 45                // -
                || byte == 46                // .
                || byte == 95                // _
                || byte == 43                // +
        }
    }
}

/// Where a GitHub Release download may be redirected to. GitHub serves release assets from
/// these hosts after a 302 from github.com; the signed redirect URL carries a query string.
public enum GitHubReleaseRedirectRule {
    public static let allowedHosts: Set<String> = [
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    public static func accepts(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https",
              let host = components.host,
              allowedHosts.contains(host),
              components.port == nil,
              components.user == nil,
              components.password == nil else {
            return false
        }
        return true
    }
}

/// Path checks for content materialised inside a staging directory.
public enum StagingPathGuard {
    /// True if `root` itself or any component of `relativePath` below it is a symbolic link.
    public static func containsSymbolicLink(
        from root: URL,
        relativePath: String,
        fileManager: FileManager = .default
    ) -> Bool {
        if (try? fileManager.destinationOfSymbolicLink(atPath: root.path)) != nil {
            return true
        }
        var candidate = root
        for component in relativePath.split(separator: "/") {
            candidate.appendPathComponent(String(component), isDirectory: false)
            if (try? fileManager.destinationOfSymbolicLink(atPath: candidate.path)) != nil {
                return true
            }
        }
        return false
    }

    /// True if `url` lies strictly inside `root` (after standardisation; resolve links first).
    public static func isLocated(_ url: URL, inside root: URL) -> Bool {
        let path = normalizedPath(url)
        let rootPath = normalizedPath(root)
        return path.hasPrefix(rootPath + "/")
    }

    public static func normalizedPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// An archive member name that would land outside the extraction directory.
    public static func isUnsafeArchiveEntryName(_ name: String) -> Bool {
        if name.isEmpty || name.hasPrefix("/") || name.contains("\\") || name.contains("\u{0}") {
            return true
        }
        return name.split(separator: "/", omittingEmptySubsequences: true).contains { $0 == ".." }
    }
}
