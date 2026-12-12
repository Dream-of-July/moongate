import Foundation

/// A release resolved from GitHub's latest-release metadata, already checked against the allowlist.
public struct ManagedComponentRelease: Equatable, Sendable {
    public let component: ManagedComponentID
    public let tag: String
    public let version: String
    public let assetURL: URL
    public let assetSize: Int64?
    public let checksumURL: URL

    public init(
        component: ManagedComponentID,
        tag: String,
        version: String,
        assetURL: URL,
        assetSize: Int64?,
        checksumURL: URL
    ) {
        self.component = component
        self.tag = tag
        self.version = version
        self.assetURL = assetURL
        self.assetSize = assetSize
        self.checksumURL = checksumURL
    }
}

public enum ComponentInstallPhase: String, Codable, Equatable, Sendable {
    case checking
    case downloading
    case verifying
    case unpacking
    case testing
    case installing
    case finished
}

/// Progress suitable for an item card: overall fraction 0...1 plus the current phase.
public struct ComponentInstallProgress: Equatable, Sendable {
    public let component: ManagedComponentID
    public let phase: ComponentInstallPhase
    public let fraction: Double

    public init(component: ManagedComponentID, phase: ComponentInstallPhase, fraction: Double) {
        self.component = component
        self.phase = phase
        self.fraction = min(max(fraction, 0), 1)
    }
}

public enum ManagedComponentError: Error, Equatable, Sendable, LocalizedError {
    case untrustedURL(String)
    case unexpectedRedirect(String)
    case httpStatus(Int, String)
    case invalidReleaseMetadata(String)
    case missingReleaseAsset(String)
    case checksum(ChecksumFileError)
    case checksumMismatch(expected: String, actual: String)
    case downloadTooLarge(Int64)
    case sizeMismatch(expected: Int64, actual: Int64)
    case unpackFailed(String)
    case unsafeArchiveEntry(String)
    case unexpectedArchiveContents(String)
    case trialRunFailed(String)
    case trialRunTimedOut
    case versionMismatch(expected: String, actual: String?)
    case operationInProgress(ManagedComponentID)
    case unavailable(ManagedComponentID, String)

    public var errorDescription: String? {
        switch self {
        case .untrustedURL(let url): return "Refused a download address outside the allowlist: \(url)"
        case .unexpectedRedirect(let url): return "Refused a redirect to an unexpected address: \(url)"
        case .httpStatus(let code, let url): return "The server answered \(code) for \(url)"
        case .invalidReleaseMetadata(let detail): return "Unexpected release information: \(detail)"
        case .missingReleaseAsset(let name): return "The release has no \(name)"
        case .checksum(let error): return "Unreadable checksum file: \(error)"
        case .checksumMismatch: return "The download is damaged (checksum mismatch)"
        case .downloadTooLarge(let limit): return "The download is larger than \(limit) bytes"
        case .sizeMismatch(let expected, let actual): return "Downloaded \(actual) bytes, expected \(expected)"
        case .unpackFailed(let detail): return "Could not unpack the download: \(detail)"
        case .unsafeArchiveEntry(let name): return "The archive contains an unsafe entry: \(name)"
        case .unexpectedArchiveContents(let detail): return "The archive does not contain exactly one executable: \(detail)"
        case .trialRunFailed(let detail): return "The new version did not start: \(detail)"
        case .trialRunTimedOut: return "The new version did not answer in time"
        case .versionMismatch(let expected, let actual): return "The new version reports \(actual ?? "nothing"), expected \(expected)"
        case .operationInProgress(let id): return "\(id.rawValue) is already being updated"
        case .unavailable(let id, let detail): return "\(id.rawValue) is not available: \(detail)"
        }
    }
}

#if os(macOS)
/// Resolves, downloads, verifies, unpacks, trial-runs and publishes one managed component.
///
/// Pipeline: latest-release JSON -> asset + checksum file into staging -> SHA-256 against the
/// checksum file -> unpack (zip via `ditto`, after listing entries) -> chmod +x, strip quarantine
/// -> `--version` trial run (must report the release version) -> atomic publish into bin/ with the
/// old copy kept in previous/. Any failure deletes staging and leaves bin/ untouched. Creating the
/// staging directory first clears leftovers of crashed runs (see `ManagedComponentStore`).
///
/// Trust model: the allowlist pins publisher, repository and file names, and redirects may only
/// go to GitHub's asset hosts. The checksum comes from the same release as the asset, so it
/// detects corruption, not a malicious publisher.
public struct ManagedComponentInstaller: Sendable {
    public let store: ManagedComponentStore
    private let transport: any ComponentDownloadTransport
    private let runner: any ComponentProcessRunner
    private let trialRunTimeout: TimeInterval
    private let unpackTimeout: TimeInterval
    private let now: @Sendable () -> Date
    private let removeQuarantine: @Sendable (URL) -> Void

    public static let dittoURL = URL(fileURLWithPath: "/usr/bin/ditto")
    public static let zipinfoURL = URL(fileURLWithPath: "/usr/bin/zipinfo")

    public init(
        store: ManagedComponentStore,
        transport: any ComponentDownloadTransport,
        runner: any ComponentProcessRunner,
        trialRunTimeout: TimeInterval = 60,
        unpackTimeout: TimeInterval = 120,
        now: @escaping @Sendable () -> Date = { Date() },
        removeQuarantine: @escaping @Sendable (URL) -> Void = ManagedComponentInstaller.stripQuarantine
    ) {
        self.store = store
        self.transport = transport
        self.runner = runner
        self.trialRunTimeout = trialRunTimeout
        self.unpackTimeout = unpackTimeout
        self.now = now
        self.removeQuarantine = removeQuarantine
    }

    // MARK: Release metadata

    public func resolveLatestRelease(_ spec: ManagedComponentSpec) async throws -> ManagedComponentRelease {
        let url = spec.latestReleaseAPIURL
        let (data, response) = try await transport.data(from: url, allowRedirect: { _ in false })
        guard (200..<300).contains(response.statusCode) else {
            throw ManagedComponentError.httpStatus(response.statusCode, url.absoluteString)
        }
        guard response.finalURL == url else {
            throw ManagedComponentError.unexpectedRedirect(response.finalURL.absoluteString)
        }
        return try Self.release(fromLatestReleaseJSON: data, spec: spec)
    }

    private struct LatestReleaseJSON: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int64?
        }
        let tag_name: String
        let assets: [Asset]
    }

    /// Pure: picks this spec's asset and checksum file out of GitHub's latest-release JSON and
    /// requires both URLs to be the canonical allowlisted address for the tag.
    public static func release(
        fromLatestReleaseJSON data: Data,
        spec: ManagedComponentSpec
    ) throws -> ManagedComponentRelease {
        let json: LatestReleaseJSON
        do {
            json = try JSONDecoder().decode(LatestReleaseJSON.self, from: data)
        } catch {
            throw ManagedComponentError.invalidReleaseMetadata("not a release object")
        }
        let tag = json.tag_name
        guard GitHubReleaseAssetURLRule.isSafeReleasePathSegment(tag),
              let version = spec.version(fromTag: tag) else {
            throw ManagedComponentError.invalidReleaseMetadata("unexpected tag \(tag)")
        }
        func assetURL(named name: String) throws -> (URL, Int64?) {
            guard let asset = json.assets.first(where: { $0.name == name }) else {
                throw ManagedComponentError.missingReleaseAsset(name)
            }
            guard let url = URL(string: asset.browser_download_url),
                  let match = spec.assetRule.match(url),
                  match.tag == tag, match.assetName == name else {
                throw ManagedComponentError.untrustedURL(asset.browser_download_url)
            }
            return (url, asset.size)
        }
        let (asset, size) = try assetURL(named: spec.assetName)
        let (checksum, _) = try assetURL(named: spec.checksumAssetName)
        return ManagedComponentRelease(
            component: spec.id,
            tag: tag,
            version: version,
            assetURL: asset,
            assetSize: size,
            checksumURL: checksum
        )
    }

    // MARK: Install

    @discardableResult
    public func install(
        _ spec: ManagedComponentSpec,
        release: ManagedComponentRelease,
        progress: @escaping @Sendable (ComponentInstallProgress) -> Void = { _ in }
    ) async throws -> ManagedComponentRecord {
        @Sendable func report(_ phase: ComponentInstallPhase, _ fraction: Double) {
            progress(ComponentInstallProgress(component: spec.id, phase: phase, fraction: fraction))
        }
        // Re-check even though `release(fromLatestReleaseJSON:)` already did: callers may build
        // a release by hand.
        for url in [release.assetURL, release.checksumURL] {
            guard let match = spec.assetRule.match(url), match.tag == release.tag else {
                throw ManagedComponentError.untrustedURL(url.absoluteString)
            }
        }
        guard spec.assetRule.match(release.assetURL)?.assetName == spec.assetName,
              spec.assetRule.match(release.checksumURL)?.assetName == spec.checksumAssetName else {
            throw ManagedComponentError.untrustedURL(release.assetURL.absoluteString)
        }

        let fm = FileManager.default
        let staging = try store.makeStagingDirectory(for: spec.id)
        defer { store.removeStagingDirectory(staging) }
        try Task.checkCancellation()
        report(.downloading, 0.02)

        // Checksum file (small) first, then the asset.
        let allowRedirect: @Sendable (URL) -> Bool = { GitHubReleaseRedirectRule.accepts($0) }
        let (checksumData, checksumResponse) = try await transport.data(
            from: release.checksumURL,
            allowRedirect: allowRedirect
        )
        try Self.validate(checksumResponse, requested: release.checksumURL)
        let expectedDigest: String
        do {
            expectedDigest = try ChecksumFile.sha256(
                for: spec.assetName,
                in: String(decoding: checksumData, as: UTF8.self)
            )
        } catch let error as ChecksumFileError {
            throw ManagedComponentError.checksum(error)
        }
        try Task.checkCancellation()

        let downloadDirectory = staging.appendingPathComponent("download", isDirectory: true)
        try fm.createDirectory(at: downloadDirectory, withIntermediateDirectories: false)
        let assetFile = downloadDirectory.appendingPathComponent(spec.assetName, isDirectory: false)
        let limit = min(spec.maxDownloadBytes, release.assetSize.map { $0 + 1 } ?? spec.maxDownloadBytes)
        let expectedSize = release.assetSize
        let assetResponse: ComponentHTTPResponse
        do {
            assetResponse = try await transport.download(
                from: release.assetURL,
                to: assetFile,
                maxBytes: limit,
                allowRedirect: allowRedirect,
                progress: { received, total in
                    let denominator = Double(total ?? expectedSize ?? 0)
                    let share = denominator > 0 ? min(Double(received) / denominator, 1) : 0
                    report(.downloading, 0.02 + 0.86 * share)
                }
            )
        } catch ComponentTransportError.tooLarge(let limit) {
            throw ManagedComponentError.downloadTooLarge(limit)
        }
        try Self.validate(assetResponse, requested: release.assetURL)
        try Task.checkCancellation()

        // Verify.
        report(.verifying, 0.9)
        let actualSize = (try? fm.attributesOfItem(atPath: assetFile.path)[.size] as? NSNumber)?.int64Value ?? -1
        if let expectedSize, expectedSize != actualSize {
            throw ManagedComponentError.sizeMismatch(expected: expectedSize, actual: actualSize)
        }
        let actualDigest = try ASRModelStore.sha256(of: assetFile)
        guard actualDigest == expectedDigest else {
            throw ManagedComponentError.checksumMismatch(expected: expectedDigest, actual: actualDigest)
        }

        // Unpack.
        report(.unpacking, 0.92)
        let payload = staging.appendingPathComponent("payload", isDirectory: true)
        try fm.createDirectory(at: payload, withIntermediateDirectories: false)
        let executable = try await unpack(assetFile, spec: spec, into: payload)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        removeQuarantine(executable)
        try Task.checkCancellation()

        // Trial run.
        report(.testing, 0.95)
        let result: ComponentProcessResult
        do {
            result = try await runner.run(executable, arguments: ["--version"], timeout: trialRunTimeout)
        } catch {
            throw ManagedComponentError.trialRunFailed(String(describing: error))
        }
        if result.timedOut { throw ManagedComponentError.trialRunTimedOut }
        guard result.exitCode == 0 else {
            throw ManagedComponentError.trialRunFailed("exit code \(result.exitCode)")
        }
        let reported = spec.parseVersionOutput(result.standardOutput)
        guard reported == release.version else {
            throw ManagedComponentError.versionMismatch(expected: release.version, actual: reported)
        }
        try Task.checkCancellation()

        // Publish.
        report(.installing, 0.98)
        let record = ManagedComponentRecord(
            component: spec.id,
            version: release.version,
            sha256: try ASRModelStore.sha256(of: executable),
            assetSHA256: actualDigest,
            sourceURL: release.assetURL,
            installedAt: now()
        )
        try store.commit(stagedExecutable: executable, spec: spec, record: record)
        report(.finished, 1)
        return record
    }

    // MARK: Steps

    private static func validate(_ response: ComponentHTTPResponse, requested: URL) throws {
        if response.finalURL != requested, !GitHubReleaseRedirectRule.accepts(response.finalURL) {
            throw ManagedComponentError.unexpectedRedirect(response.finalURL.absoluteString)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw ManagedComponentError.httpStatus(response.statusCode, requested.absoluteString)
        }
    }

    private func unpack(_ asset: URL, spec: ManagedComponentSpec, into payload: URL) async throws -> URL {
        let fm = FileManager.default
        switch spec.packaging {
        case .executable:
            let destination = payload.appendingPathComponent(spec.executableName, isDirectory: false)
            try fm.moveItem(at: asset, to: destination)
            return destination
        case .zip:
            // List entries before extracting so `../` or absolute members never reach the disk.
            let listing = try await runner.run(Self.zipinfoURL, arguments: ["-1", asset.path], timeout: unpackTimeout)
            guard listing.exitCode == 0, !listing.timedOut else {
                throw ManagedComponentError.unpackFailed("could not list the archive")
            }
            for name in listing.standardOutput.split(whereSeparator: \.isNewline).map(String.init)
            where StagingPathGuard.isUnsafeArchiveEntryName(name) {
                throw ManagedComponentError.unsafeArchiveEntry(name)
            }
            let extraction = try await runner.run(
                Self.dittoURL,
                arguments: ["-x", "-k", asset.path, payload.path],
                timeout: unpackTimeout
            )
            guard extraction.exitCode == 0, !extraction.timedOut else {
                throw ManagedComponentError.unpackFailed("ditto exit code \(extraction.exitCode)")
            }
            return try Self.singleExecutable(in: payload, named: spec.executableName)
        }
    }

    /// Exactly one regular file named `name`, no symbolic links, nothing outside `root`.
    static func singleExecutable(in root: URL, named name: String) throws -> URL {
        let fm = FileManager.default
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: []) else {
            throw ManagedComponentError.unpackFailed("could not read the unpacked files")
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: Set(keys))
            let relative = relativePath(of: url, under: root, resolvedRoot: resolvedRoot)
            if values.isSymbolicLink == true {
                throw ManagedComponentError.unsafeArchiveEntry(relative)
            }
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            guard StagingPathGuard.isLocated(resolved, inside: resolvedRoot) else {
                throw ManagedComponentError.unsafeArchiveEntry(relative)
            }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else {
                throw ManagedComponentError.unsafeArchiveEntry(relative)
            }
            files.append(url)
        }
        guard files.count == 1, let only = files.first, only.lastPathComponent == name else {
            let names = files.map(\.lastPathComponent).sorted().joined(separator: ", ")
            throw ManagedComponentError.unexpectedArchiveContents(names.isEmpty ? "empty" : names)
        }
        return only
    }

    private static func relativePath(of url: URL, under root: URL, resolvedRoot: URL) -> String {
        let path = url.standardizedFileURL.path
        for base in [root.standardizedFileURL.path, resolvedRoot.path] where path.hasPrefix(base + "/") {
            return String(path.dropFirst(base.count))
        }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        if resolved.hasPrefix(resolvedRoot.path + "/") { return String(resolved.dropFirst(resolvedRoot.path.count)) }
        return "/" + url.lastPathComponent
    }

    /// Removes `com.apple.quarantine` if present (ignored when absent).
    public static let stripQuarantine: @Sendable (URL) -> Void = { url in
        _ = url.withUnsafeFileSystemRepresentation { path in
            path.map { removexattr($0, "com.apple.quarantine", XATTR_NOFOLLOW) }
        }
    }
}
#endif
