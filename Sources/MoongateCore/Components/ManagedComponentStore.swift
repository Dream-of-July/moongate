import Foundation

/// One installed copy of a managed component.
public struct ManagedComponentRecord: Codable, Equatable, Sendable {
    public let component: ManagedComponentID
    public let version: String
    /// SHA-256 of the installed executable (re-checked before a rollback).
    public let sha256: String
    /// SHA-256 of the downloaded release asset, as verified against the release's checksum file.
    public let assetSHA256: String
    public let sourceURL: URL
    public let installedAt: Date

    public init(
        component: ManagedComponentID,
        version: String,
        sha256: String,
        assetSHA256: String,
        sourceURL: URL,
        installedAt: Date
    ) {
        self.component = component
        self.version = version
        self.sha256 = sha256
        self.assetSHA256 = assetSHA256
        self.sourceURL = sourceURL
        self.installedAt = installedAt
    }
}

/// `<components>/manifest.json`. Keys are component raw values so unknown entries written by a
/// newer build survive a round trip through an older one. The update-check timestamps live here,
/// not in settings.json (which is shared with Windows).
public struct ManagedComponentsManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var current: [String: ManagedComponentRecord]
    public var previous: [String: ManagedComponentRecord]
    public var lastCheckedAt: [String: Date]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        current: [String: ManagedComponentRecord] = [:],
        previous: [String: ManagedComponentRecord] = [:],
        lastCheckedAt: [String: Date] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.current = current
        self.previous = previous
        self.lastCheckedAt = lastCheckedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        current = try container.decodeIfPresent([String: ManagedComponentRecord].self, forKey: .current) ?? [:]
        previous = try container.decodeIfPresent([String: ManagedComponentRecord].self, forKey: .previous) ?? [:]
        lastCheckedAt = try container.decodeIfPresent([String: Date].self, forKey: .lastCheckedAt) ?? [:]
    }

    public func currentRecord(_ id: ManagedComponentID) -> ManagedComponentRecord? { current[id.rawValue] }
    public func previousRecord(_ id: ManagedComponentID) -> ManagedComponentRecord? { previous[id.rawValue] }
    public func lastChecked(_ id: ManagedComponentID) -> Date? { lastCheckedAt[id.rawValue] }
}

public enum ManagedComponentStoreError: Error, Equatable, Sendable {
    case commitFailed(String)
    case nothingToRollBack(ManagedComponentID)
    case previousVersionCorrupted(ManagedComponentID)
}

#if os(macOS)
/// On-disk layout under `<AppSettings.supportDirectory>/components/`:
///
///     bin/<name>        current executables (what ComponentLocator calls "app-managed")
///     previous/<name>   the last good version, for rollback
///     staging/<id>-<uuid>/   per-install scratch space, always deleted afterwards
///     manifest.json     versions, checksums, sources, install and check times
///
/// All directories live on one volume, so publishing is a `rename(2)` that atomically replaces
/// `bin/<name>`: a running download never sees a missing or half-written executable.
public struct ManagedComponentStore: Sendable {
    public let rootDirectory: URL

    public init(rootDirectory: URL = ComponentLocator.defaultComponentsDirectory) {
        self.rootDirectory = rootDirectory.standardizedFileURL
    }

    public var binDirectory: URL { rootDirectory.appendingPathComponent("bin", isDirectory: true) }
    public var previousDirectory: URL { rootDirectory.appendingPathComponent("previous", isDirectory: true) }
    public var stagingRootDirectory: URL { rootDirectory.appendingPathComponent("staging", isDirectory: true) }
    public var manifestURL: URL { rootDirectory.appendingPathComponent("manifest.json", isDirectory: false) }

    public func installedExecutableURL(for spec: ManagedComponentSpec) -> URL {
        binDirectory.appendingPathComponent(spec.executableName, isDirectory: false)
    }

    public func previousExecutableURL(for spec: ManagedComponentSpec) -> URL {
        previousDirectory.appendingPathComponent(spec.executableName, isDirectory: false)
    }

    // MARK: Manifest

    /// Missing or unreadable manifest reads as empty; bin/ is never touched because of it.
    public func loadManifest() -> ManagedComponentsManifest {
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? Self.decoder().decode(ManagedComponentsManifest.self, from: data) else {
            return ManagedComponentsManifest()
        }
        return manifest
    }

    public func saveManifest(_ manifest: ManagedComponentsManifest) throws {
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        try Self.encoder().encode(manifest).write(to: manifestURL, options: .atomic)
    }

    public func recordUpdateCheck(_ id: ManagedComponentID, at date: Date) throws {
        var manifest = loadManifest()
        manifest.lastCheckedAt[id.rawValue] = date
        try saveManifest(manifest)
    }

    // MARK: Staging

    public func makeStagingDirectory(for id: ManagedComponentID) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: stagingRootDirectory, withIntermediateDirectories: true)
        let url = stagingRootDirectory.appendingPathComponent("\(id.rawValue)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    // MARK: Publish

    /// Publishes a verified staged executable: the current `bin/<name>` becomes `previous/<name>`,
    /// the staged file atomically replaces `bin/<name>`, and the manifest is updated. On failure
    /// bin/ and previous/ are left as they were.
    public func commit(stagedExecutable: URL, spec: ManagedComponentSpec, record: ManagedComponentRecord) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: previousDirectory, withIntermediateDirectories: true)
        let destination = installedExecutableURL(for: spec)
        let previous = previousExecutableURL(for: spec)
        let hadCurrent = Self.itemExists(destination)

        let oldManifest = loadManifest()
        var manifest = oldManifest
        if hadCurrent {
            // A current file without a record (unreadable manifest) leaves previous unrecorded,
            // so rollback refuses it instead of trusting an unknown binary.
            manifest.previous[spec.id.rawValue] = oldManifest.current[spec.id.rawValue]
        }
        manifest.current[spec.id.rawValue] = record

        // 1. Hard-link the current executable to a temporary name inside previous/.
        var incoming: URL?
        if hadCurrent {
            let temp = previousDirectory.appendingPathComponent(".\(spec.executableName).incoming-\(UUID().uuidString)")
            do {
                try Self.linkOrCopy(destination, to: temp)
            } catch {
                throw ManagedComponentStoreError.commitFailed("could not keep the current version: \(error)")
            }
            incoming = temp
        }
        // 2. Manifest first: if it cannot be written nothing on disk has changed yet.
        do {
            try saveManifest(manifest)
        } catch {
            if let incoming { try? fm.removeItem(at: incoming) }
            throw ManagedComponentStoreError.commitFailed("could not write the manifest: \(error)")
        }
        // 3. Atomically replace bin/<name>.
        guard Darwin.rename(stagedExecutable.path, destination.path) == 0 else {
            let reason = String(cString: strerror(errno))
            if let incoming { try? fm.removeItem(at: incoming) }
            try? saveManifest(oldManifest)
            throw ManagedComponentStoreError.commitFailed("could not publish: \(reason)")
        }
        // 4. The kept copy atomically replaces the older previous/<name>.
        if let incoming, Darwin.rename(incoming.path, previous.path) != 0 {
            try? fm.removeItem(at: incoming)
        }
    }

    /// Restores `previous/<name>` into bin/ after re-checking its SHA-256. The replaced current
    /// version becomes the new previous, so a rollback can itself be undone.
    @discardableResult
    public func rollback(spec: ManagedComponentSpec) throws -> ManagedComponentRecord {
        let fm = FileManager.default
        var manifest = loadManifest()
        let previous = previousExecutableURL(for: spec)
        let destination = installedExecutableURL(for: spec)
        guard let previousRecord = manifest.previousRecord(spec.id), Self.itemExists(previous) else {
            throw ManagedComponentStoreError.nothingToRollBack(spec.id)
        }
        guard Self.isRegularFile(previous),
              let digest = try? ASRModelStore.sha256(of: previous),
              digest == previousRecord.sha256 else {
            throw ManagedComponentStoreError.previousVersionCorrupted(spec.id)
        }
        try fm.createDirectory(at: binDirectory, withIntermediateDirectories: true)

        var keptCurrent: URL?
        if Self.itemExists(destination) {
            let temp = previousDirectory.appendingPathComponent(".\(spec.executableName).rollback-\(UUID().uuidString)")
            try Self.linkOrCopy(destination, to: temp)
            keptCurrent = temp
        }
        guard Darwin.rename(previous.path, destination.path) == 0 else {
            let reason = String(cString: strerror(errno))
            if let keptCurrent { try? fm.removeItem(at: keptCurrent) }
            throw ManagedComponentStoreError.commitFailed("could not restore: \(reason)")
        }
        if let keptCurrent, Darwin.rename(keptCurrent.path, previous.path) != 0 {
            try? fm.removeItem(at: keptCurrent)
        }
        let oldCurrent = manifest.currentRecord(spec.id)
        manifest.current[spec.id.rawValue] = previousRecord
        manifest.previous[spec.id.rawValue] = (keptCurrent != nil && Self.itemExists(previous)) ? oldCurrent : nil
        try saveManifest(manifest)
        return previousRecord
    }

    // MARK: Helpers

    static func itemExists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    static func isRegularFile(_ url: URL) -> Bool {
        let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
        return type == .typeRegular
    }

    private static func linkOrCopy(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if itemExists(destination) { try fm.removeItem(at: destination) }
        do {
            try fm.linkItem(at: source, to: destination)
        } catch {
            try fm.copyItem(at: source, to: destination)
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
#endif
