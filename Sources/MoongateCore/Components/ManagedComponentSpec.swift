import Foundation

/// Executables the app downloads and keeps fresh itself. ffmpeg/ffprobe are not managed:
/// they keep coming from Homebrew.
public enum ManagedComponentID: String, Codable, CaseIterable, Sendable {
    case ytDlp = "yt-dlp"
    case deno
}

public enum ComponentCPU: String, Codable, Sendable {
    case arm64
    case x86_64

    public static var current: ComponentCPU {
        #if arch(arm64)
        .arm64
        #else
        .x86_64
        #endif
    }
}

public enum ManagedComponentPackaging: String, Codable, Sendable {
    /// The release asset is the executable itself (yt-dlp_macos).
    case executable
    /// The release asset is a zip holding exactly one executable (deno-*.zip).
    case zip
}

public enum ComponentVersionScheme: String, Codable, Sendable {
    /// yt-dlp: `YYYY.MM.DD[.N]`, compared numerically part by part.
    case dateTag
    /// deno: `MAJOR.MINOR.PATCH[-pre]`.
    case semver
}

/// Where a managed component comes from and how to recognise a good copy.
public struct ManagedComponentSpec: Equatable, Sendable {
    public let id: ManagedComponentID
    /// File name under `<components>/bin` (what `ComponentLocator` looks for).
    public let executableName: String
    public let owner: String
    public let repository: String
    public let assetName: String
    public let checksumAssetName: String
    public let packaging: ManagedComponentPackaging
    public let versionScheme: ComponentVersionScheme
    /// Refuse anything larger (the real assets are ~40 MB).
    public let maxDownloadBytes: Int64

    public init(
        id: ManagedComponentID,
        executableName: String,
        owner: String,
        repository: String,
        assetName: String,
        checksumAssetName: String,
        packaging: ManagedComponentPackaging,
        versionScheme: ComponentVersionScheme,
        maxDownloadBytes: Int64 = 300 * 1024 * 1024
    ) {
        self.id = id
        self.executableName = executableName
        self.owner = owner
        self.repository = repository
        self.assetName = assetName
        self.checksumAssetName = checksumAssetName
        self.packaging = packaging
        self.versionScheme = versionScheme
        self.maxDownloadBytes = maxDownloadBytes
    }

    public static let ytDlp = ManagedComponentSpec(
        id: .ytDlp,
        executableName: "yt-dlp",
        owner: "yt-dlp",
        repository: "yt-dlp",
        assetName: "yt-dlp_macos",
        checksumAssetName: "SHA2-256SUMS",
        packaging: .executable,
        versionScheme: .dateTag
    )

    public static func deno(cpu: ComponentCPU = .current) -> ManagedComponentSpec {
        let asset = cpu == .arm64 ? "deno-aarch64-apple-darwin.zip" : "deno-x86_64-apple-darwin.zip"
        return ManagedComponentSpec(
            id: .deno,
            executableName: "deno",
            owner: "denoland",
            repository: "deno",
            assetName: asset,
            checksumAssetName: asset + ".sha256sum",
            packaging: .zip,
            versionScheme: .semver
        )
    }

    public static func spec(for id: ManagedComponentID, cpu: ComponentCPU = .current) -> ManagedComponentSpec {
        switch id {
        case .ytDlp: return .ytDlp
        case .deno: return .deno(cpu: cpu)
        }
    }

    public var tool: ComponentLocator.Tool {
        switch id {
        case .ytDlp: return .ytDlp
        case .deno: return .deno
        }
    }

    /// Fixed metadata endpoint; never built from untrusted input.
    public var latestReleaseAPIURL: URL {
        URL(string: "https://api.github.com/repos/\(owner)/\(repository)/releases/latest")!
    }

    /// `/<owner>/<repository>/releases/download/`.
    public var releaseDownloadPathPrefix: String {
        "/\(owner)/\(repository)/releases/download/"
    }

    /// Exact host, exact repository path, exact asset file names, no query or fragment.
    public var assetRule: GitHubReleaseAssetURLRule {
        GitHubReleaseAssetURLRule(
            owner: owner,
            repository: repository,
            allowedAssetNames: [assetName, checksumAssetName],
            isCaseSensitive: true
        )
    }

    /// Canonical download URL for one of this spec's assets in `tag`.
    public func downloadURL(tag: String, assetName: String) -> URL? {
        guard GitHubReleaseAssetURLRule.isSafeReleasePathSegment(tag) else { return nil }
        return URL(string: "https://\(GitHubReleaseAssetURLRule.host)\(releaseDownloadPathPrefix)\(tag)/\(assetName)")
    }

    /// Version string for a release tag; nil if the tag does not look like this project's tags.
    public func version(fromTag tag: String) -> String? {
        switch versionScheme {
        case .dateTag:
            return ComponentVersion.isDateTag(tag) ? tag : nil
        case .semver:
            guard tag.hasPrefix("v") else { return nil }
            let version = String(tag.dropFirst())
            return ComponentVersion.isSemver(version) ? version : nil
        }
    }

    /// Version printed by `<executable> --version`.
    /// yt-dlp prints `2026.12.06`; deno prints `deno 2.9.9 (stable, release, aarch64-apple-darwin)` first.
    public func parseVersionOutput(_ output: String) -> String? {
        guard let firstLine = output
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty }) else { return nil }
        switch versionScheme {
        case .dateTag:
            return ComponentVersion.isDateTag(firstLine) ? firstLine : nil
        case .semver:
            let tokens = firstLine.split(separator: " ").map(String.init)
            guard tokens.count >= 2, tokens[0] == executableName,
                  ComponentVersion.isSemver(tokens[1]) else { return nil }
            return tokens[1]
        }
    }
}

// MARK: - Versions

public enum ComponentVersion {
    public static func isDateTag(_ value: String) -> Bool {
        value.range(of: #"^[0-9]{4}\.[0-9]{2}\.[0-9]{2}(\.[0-9]+)?$"#, options: .regularExpression) != nil
    }

    public static func isSemver(_ value: String) -> Bool {
        value.range(
            of: #"^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$"#,
            options: .regularExpression
        ) != nil
    }

    /// nil when either value does not follow `scheme`.
    public static func compare(_ lhs: String, _ rhs: String, scheme: ComponentVersionScheme) -> ComparisonResult? {
        switch scheme {
        case .dateTag:
            guard isDateTag(lhs), isDateTag(rhs) else { return nil }
            return compareNumericParts(numericParts(lhs), numericParts(rhs))
        case .semver:
            let left = lhs.hasPrefix("v") ? String(lhs.dropFirst()) : lhs
            let right = rhs.hasPrefix("v") ? String(rhs.dropFirst()) : rhs
            guard isSemver(left), isSemver(right) else { return nil }
            let (leftCore, leftPre) = splitPrerelease(left)
            let (rightCore, rightPre) = splitPrerelease(right)
            let core = compareNumericParts(numericParts(leftCore), numericParts(rightCore))
            if core != .orderedSame { return core }
            switch (leftPre, rightPre) {
            case (nil, nil): return .orderedSame
            case (nil, _): return .orderedDescending   // 1.0.0 > 1.0.0-rc.1
            case (_, nil): return .orderedAscending
            case let (l?, r?): return comparePrerelease(l, r)
            }
        }
    }

    private static func numericParts(_ value: String) -> [Int] {
        value.split(separator: ".").map { Int($0) ?? 0 }
    }

    private static func compareNumericParts(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
        for index in 0..<max(lhs.count, rhs.count) {
            let l = index < lhs.count ? lhs[index] : 0
            let r = index < rhs.count ? rhs[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }

    private static func splitPrerelease(_ value: String) -> (String, String?) {
        guard let dash = value.firstIndex(of: "-") else { return (value, nil) }
        return (String(value[..<dash]), String(value[value.index(after: dash)...]))
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let l = lhs.split(separator: "."), r = rhs.split(separator: ".")
        for index in 0..<max(l.count, r.count) {
            guard index < l.count else { return .orderedAscending }
            guard index < r.count else { return .orderedDescending }
            switch (Int(l[index]), Int(r[index])) {
            case let (a?, b?):
                if a != b { return a < b ? .orderedAscending : .orderedDescending }
            case (.some, nil): return .orderedAscending
            case (nil, .some): return .orderedDescending
            case (nil, nil):
                if l[index] != r[index] { return l[index] < r[index] ? .orderedAscending : .orderedDescending }
            }
        }
        return .orderedSame
    }
}

// MARK: - Checksum files

public enum ChecksumFileError: Error, Equatable, Sendable {
    case notFound(assetName: String)
    case malformed
}

/// Parses `sha256sum`-style files: `SHA2-256SUMS` (one `<64hex>  <name>` line per asset) and
/// deno's `<asset>.sha256sum` (a single such line). A `*` before the name (binary mode) is accepted.
///
/// The checksum file comes from the same GitHub Release as the asset. It detects a corrupted or
/// truncated download; it cannot detect a malicious publisher or a compromised release.
public enum ChecksumFile {
    public static func sha256(for assetName: String, in text: String) throws -> String {
        var sawLine = false
        var bareDigests: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            sawLine = true
            let tokens = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard let digestToken = tokens.first else { continue }
            let digest = digestToken.lowercased()
            guard isSHA256(digest) else { continue }
            guard tokens.count == 2 else {
                bareDigests.append(digest)
                continue
            }
            var name = tokens[1].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") { name.removeFirst() }
            if name.hasPrefix("./") { name.removeFirst(2) }
            if name == assetName { return digest }
        }
        // A file holding only one bare digest (no name) is accepted as that asset's digest.
        if bareDigests.count == 1, sawLine, text.split(whereSeparator: \.isNewline)
            .filter({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }).count == 1 {
            return bareDigests[0]
        }
        if !sawLine { throw ChecksumFileError.malformed }
        throw ChecksumFileError.notFound(assetName: assetName)
    }

    public static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
