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

/// Any JSON value, kept verbatim so manifest entries this build does not understand survive a
/// load-modify-save cycle unchanged.
public indirect enum ManifestJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([ManifestJSONValue])
    case object([String: ManifestJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([ManifestJSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: ManifestJSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// `<components>/manifest.json`. Keys are component raw values. Decoding is lenient: an entry
/// this build cannot decode (an unknown component such as `current["ffmpeg"]` written by a newer
/// build, or a record in a newer format) is kept as raw JSON in `unknown*` and written back
/// unchanged, so it never makes the whole manifest unreadable or gets lost. Unknown top-level
/// keys are kept the same way. The update-check timestamps live here, not in settings.json
/// (which is shared with Windows).
public struct ManagedComponentsManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var current: [String: ManagedComponentRecord]
    public var previous: [String: ManagedComponentRecord]
    public var lastCheckedAt: [String: Date]
    /// Entries of `current` / `previous` / `lastCheckedAt` this build could not decode.
    public var unknownCurrent: [String: ManifestJSONValue]
    public var unknownPrevious: [String: ManifestJSONValue]
    public var unknownLastCheckedAt: [String: ManifestJSONValue]
    /// Top-level keys this build does not know.
    public var unknownTopLevel: [String: ManifestJSONValue]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        current: [String: ManagedComponentRecord] = [:],
        previous: [String: ManagedComponentRecord] = [:],
        lastCheckedAt: [String: Date] = [:],
        unknownCurrent: [String: ManifestJSONValue] = [:],
        unknownPrevious: [String: ManifestJSONValue] = [:],
        unknownLastCheckedAt: [String: ManifestJSONValue] = [:],
        unknownTopLevel: [String: ManifestJSONValue] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.current = current
        self.previous = previous
        self.lastCheckedAt = lastCheckedAt
        self.unknownCurrent = unknownCurrent
        self.unknownPrevious = unknownPrevious
        self.unknownLastCheckedAt = unknownLastCheckedAt
        self.unknownTopLevel = unknownTopLevel
    }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private static let schemaVersionKey = "schemaVersion"
    private static let currentKey = "current"
    private static let previousKey = "previous"
    private static let lastCheckedAtKey = "lastCheckedAt"
    private static let knownKeys: Set<String> = [schemaVersionKey, currentKey, previousKey, lastCheckedAtKey]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let decodedSchema: Int?? = try? container.decodeIfPresent(Int.self, forKey: Key(Self.schemaVersionKey))
        schemaVersion = (decodedSchema ?? nil) ?? Self.currentSchemaVersion

        func section<T: Decodable>(
            _ name: String,
            _ type: T.Type,
            accept: (String) -> Bool
        ) throws -> ([String: T], [String: ManifestJSONValue]) {
            guard container.contains(Key(name)) else { return ([:], [:]) }
            guard let nested = try? container.nestedContainer(keyedBy: Key.self, forKey: Key(name)) else {
                // Not an object at all: keep the whole value verbatim under the section name.
                throw SectionShapeError()
            }
            var typed: [String: T] = [:]
            var raw: [String: ManifestJSONValue] = [:]
            for key in nested.allKeys {
                if accept(key.stringValue), let value = try? nested.decode(T.self, forKey: key) {
                    typed[key.stringValue] = value
                } else {
                    raw[key.stringValue] = try nested.decode(ManifestJSONValue.self, forKey: key)
                }
            }
            return (typed, raw)
        }

        var topLevel: [String: ManifestJSONValue] = [:]
        func lenientSection<T: Decodable>(
            _ name: String,
            _ type: T.Type,
            accept: (String) -> Bool
        ) throws -> ([String: T], [String: ManifestJSONValue]) {
            do {
                return try section(name, type, accept: accept)
            } catch is SectionShapeError {
                topLevel[name] = try container.decode(ManifestJSONValue.self, forKey: Key(name))
                return ([:], [:])
            }
        }
        let isKnownComponent: (String) -> Bool = { ManagedComponentID(rawValue: $0) != nil }
        (current, unknownCurrent) = try lenientSection(Self.currentKey, ManagedComponentRecord.self, accept: isKnownComponent)
        (previous, unknownPrevious) = try lenientSection(Self.previousKey, ManagedComponentRecord.self, accept: isKnownComponent)
        (lastCheckedAt, unknownLastCheckedAt) = try lenientSection(Self.lastCheckedAtKey, Date.self, accept: isKnownComponent)
        for key in container.allKeys where !Self.knownKeys.contains(key.stringValue) {
            topLevel[key.stringValue] = try container.decode(ManifestJSONValue.self, forKey: key)
        }
        unknownTopLevel = topLevel
    }

    private struct SectionShapeError: Error {}

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for (key, value) in unknownTopLevel where !Self.knownKeys.contains(key) || !hasTypedSection(key) {
            try container.encode(value, forKey: Key(key))
        }
        try container.encode(schemaVersion, forKey: Key(Self.schemaVersionKey))

        func section<T: Encodable>(_ name: String, _ typed: [String: T], _ raw: [String: ManifestJSONValue]) throws {
            var nested = container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
            for (key, value) in raw where typed[key] == nil {
                try nested.encode(value, forKey: Key(key))
            }
            for (key, value) in typed {
                try nested.encode(value, forKey: Key(key))
            }
        }
        if hasTypedSection(Self.currentKey) { try section(Self.currentKey, current, unknownCurrent) }
        if hasTypedSection(Self.previousKey) { try section(Self.previousKey, previous, unknownPrevious) }
        if hasTypedSection(Self.lastCheckedAtKey) { try section(Self.lastCheckedAtKey, lastCheckedAt, unknownLastCheckedAt) }
    }

    /// A section kept verbatim because it was not an object is written back as it was, unless
    /// this build has since put typed entries into it.
    private func hasTypedSection(_ name: String) -> Bool {
        guard unknownTopLevel[name] != nil else { return true }
        switch name {
        case Self.currentKey: return !current.isEmpty
        case Self.previousKey: return !previous.isEmpty
        case Self.lastCheckedAtKey: return !lastCheckedAt.isEmpty
        default: return false
        }
    }

    public func currentRecord(_ id: ManagedComponentID) -> ManagedComponentRecord? { current[id.rawValue] }
    public func previousRecord(_ id: ManagedComponentID) -> ManagedComponentRecord? { previous[id.rawValue] }
    public func lastChecked(_ id: ManagedComponentID) -> Date? { lastCheckedAt[id.rawValue] }

    /// Sets (or clears) the current record; a raw entry for the same key is dropped.
    public mutating func setCurrent(_ record: ManagedComponentRecord?, for id: ManagedComponentID) {
        current[id.rawValue] = record
        unknownCurrent[id.rawValue] = nil
    }

    /// Sets (or clears) the previous record; a raw entry for the same key is dropped.
    public mutating func setPrevious(_ record: ManagedComponentRecord?, for id: ManagedComponentID) {
        previous[id.rawValue] = record
        unknownPrevious[id.rawValue] = nil
    }

    public mutating func setLastChecked(_ date: Date, for id: ManagedComponentID) {
        lastCheckedAt[id.rawValue] = date
        unknownLastCheckedAt[id.rawValue] = nil
    }
}

public enum ManagedComponentStoreError: Error, Equatable, Sendable {
    case commitFailed(String)
    case nothingToRollBack(ManagedComponentID)
    case previousVersionCorrupted(ManagedComponentID)
    case lockFailed(String)
    case manifestUnreadable(String)
}

/// What is on disk at `manifest.json`.
public enum ManagedComponentsManifestState: Equatable, Sendable {
    case missing
    case readable
    /// The file exists but cannot be read or parsed. The next write moves it aside to
    /// `manifest.json.unreadable-<timestamp>` before starting from an empty manifest.
    case unreadable
}

#if os(macOS)
/// On-disk layout under `<AppSettings.supportDirectory>/components/`:
///
///     bin/<name>        current executables (what ComponentLocator calls "app-managed")
///     previous/<name>   the last good version, for rollback
///     staging/<id>-<uuid>/   per-install scratch space, always deleted afterwards
///     manifest.json     versions, checksums, sources, install and check times
///     .lock             flock(2) target serialising every manifest / bin / previous change
///
/// All directories live on one volume, so publishing is a `rename(2)` that atomically replaces
/// `bin/<name>`: a running download never sees a missing or half-written executable.
///
/// Every read-modify-write of manifest.json and every swap in bin/ or previous/ runs under one
/// lock per components root: an in-process lock plus `flock(2)` on `<root>/.lock`, held for the
/// whole load-modify-save-and-rename, so the app and moongate-cli can run at the same time.
public struct ManagedComponentStore: Sendable {
    public let rootDirectory: URL

    public init(rootDirectory: URL = ComponentLocator.defaultComponentsDirectory) {
        self.rootDirectory = rootDirectory.standardizedFileURL
    }

    public var binDirectory: URL { rootDirectory.appendingPathComponent("bin", isDirectory: true) }
    public var previousDirectory: URL { rootDirectory.appendingPathComponent("previous", isDirectory: true) }
    public var stagingRootDirectory: URL { rootDirectory.appendingPathComponent("staging", isDirectory: true) }
    public var manifestURL: URL { rootDirectory.appendingPathComponent("manifest.json", isDirectory: false) }
    public var lockURL: URL { rootDirectory.appendingPathComponent(".lock", isDirectory: false) }

    public static let unreadableManifestPrefix = "manifest.json.unreadable-"

    public func installedExecutableURL(for spec: ManagedComponentSpec) -> URL {
        binDirectory.appendingPathComponent(spec.executableName, isDirectory: false)
    }

    public func previousExecutableURL(for spec: ManagedComponentSpec) -> URL {
        previousDirectory.appendingPathComponent(spec.executableName, isDirectory: false)
    }

    // MARK: Lock

    /// Runs `body` holding the components lock (in-process lock + flock on `<root>/.lock`).
    /// Not reentrant: `body` must not call another locking method of the store.
    public func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        let processLock = Self.processLocks.lock(for: rootDirectory.path)
        processLock.lock()
        defer { processLock.unlock() }
        do {
            try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        } catch {
            throw ManagedComponentStoreError.lockFailed("could not create \(rootDirectory.path): \(error)")
        }
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw ManagedComponentStoreError.lockFailed("could not open the lock file: \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw ManagedComponentStoreError.lockFailed("flock failed: \(String(cString: strerror(errno)))")
            }
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    private final class ProcessLocks: @unchecked Sendable {
        private let guardLock = NSLock()
        private var locks: [String: NSLock] = [:]

        func lock(for path: String) -> NSLock {
            guardLock.withLock {
                if let existing = locks[path] { return existing }
                let lock = NSLock()
                locks[path] = lock
                return lock
            }
        }
    }

    private static let processLocks = ProcessLocks()

    // MARK: Manifest

    /// Read-only view: a missing manifest reads as empty, and so does one that cannot be parsed
    /// at all (see `manifestState()`); nothing is written. bin/ is never touched because of it.
    public func loadManifest() -> ManagedComponentsManifest {
        if case .readable(let manifest) = readManifest() { return manifest }
        return ManagedComponentsManifest()
    }

    public func manifestState() -> ManagedComponentsManifestState {
        switch readManifest() {
        case .missing: return .missing
        case .readable: return .readable
        case .unreadable: return .unreadable
        }
    }

    /// Unreadable manifests that were moved aside, oldest first.
    public func setAsideManifestURLs() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: rootDirectory.path)) ?? []
        return names.filter { $0.hasPrefix(Self.unreadableManifestPrefix) }
            .sorted()
            .map { rootDirectory.appendingPathComponent($0, isDirectory: false) }
    }

    public func saveManifest(_ manifest: ManagedComponentsManifest) throws {
        try withExclusiveAccess {
            _ = try loadManifestForUpdate()
            try writeManifest(manifest)
        }
    }

    public func recordUpdateCheck(_ id: ManagedComponentID, at date: Date) throws {
        try withExclusiveAccess {
            var manifest = try loadManifestForUpdate()
            manifest.setLastChecked(date, for: id)
            try writeManifest(manifest)
        }
    }

    private enum ManifestRead {
        case missing
        case readable(ManagedComponentsManifest)
        case unreadable
    }

    private func readManifest() -> ManifestRead {
        guard Self.itemExists(manifestURL) else { return .missing }
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? Self.decoder().decode(ManagedComponentsManifest.self, from: data) else {
            return .unreadable
        }
        return .readable(manifest)
    }

    /// Call only while holding the lock. An unreadable manifest is never saved over: it is moved
    /// aside to `manifest.json.unreadable-<timestamp>` first, then the manifest starts empty.
    private func loadManifestForUpdate() throws -> ManagedComponentsManifest {
        switch readManifest() {
        case .missing:
            return ManagedComponentsManifest()
        case .readable(let manifest):
            return manifest
        case .unreadable:
            let stamp = Date().formatted(Self.timestampStyle)
            var target = rootDirectory.appendingPathComponent(Self.unreadableManifestPrefix + stamp)
            var counter = 1
            while Self.itemExists(target) {
                target = rootDirectory.appendingPathComponent("\(Self.unreadableManifestPrefix)\(stamp)-\(counter)")
                counter += 1
            }
            guard Darwin.rename(manifestURL.path, target.path) == 0 else {
                throw ManagedComponentStoreError.manifestUnreadable(
                    "manifest.json cannot be read and could not be moved aside: \(String(cString: strerror(errno)))"
                )
            }
            return ManagedComponentsManifest()
        }
    }

    /// Call only while holding the lock.
    private func writeManifest(_ manifest: ManagedComponentsManifest) throws {
        try Self.encoder().encode(manifest).write(to: manifestURL, options: .atomic)
    }

    // MARK: Staging

    /// Creates `staging/<id>-<uuid>/`. First, under the lock, removes leftovers of crashed runs
    /// for this component: staging directories no live install owns, and hidden
    /// `.<name>.incoming-*` / `.<name>.rollback-*` files in bin/ and previous/. Pair with
    /// `removeStagingDirectory(_:)`.
    public func makeStagingDirectory(for id: ManagedComponentID) throws -> URL {
        let executableName = ManagedComponentSpec.spec(for: id).executableName
        return try withExclusiveAccess {
            removeStaleLeftovers(for: id, executableName: executableName)
            let fm = FileManager.default
            try fm.createDirectory(at: stagingRootDirectory, withIntermediateDirectories: true)
            let url = stagingRootDirectory.appendingPathComponent("\(id.rawValue)-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            // Ownership marker: flock'ed while the install runs, released when the process dies,
            // so another process's cleanup can tell a live staging directory from a crashed one.
            let owner = url.appendingPathComponent(Self.stagingOwnerName, isDirectory: false)
            let fd = open(owner.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
            if fd >= 0 {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    Self.stagingOwners.insert(fd, for: url.path)
                } else {
                    close(fd)
                }
            }
            return url
        }
    }

    /// Releases the ownership marker and deletes a directory made by `makeStagingDirectory`.
    public func removeStagingDirectory(_ url: URL) {
        if let fd = Self.stagingOwners.remove(for: url.path) {
            flock(fd, LOCK_UN)
            close(fd)
        }
        try? FileManager.default.removeItem(at: url)
    }

    static let stagingOwnerName = ".owner"

    private func removeStaleLeftovers(for id: ManagedComponentID, executableName: String) {
        let fm = FileManager.default
        let prefix = "\(id.rawValue)-"
        for name in (try? fm.contentsOfDirectory(atPath: stagingRootDirectory.path)) ?? []
        where name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil {
            let url = stagingRootDirectory.appendingPathComponent(name, isDirectory: true)
            guard !Self.isOwnedByLiveInstall(url) else { continue }
            try? fm.removeItem(at: url)
        }
        let hiddenPrefixes = [".\(executableName).incoming-", ".\(executableName).rollback-"]
        for directory in [previousDirectory, binDirectory] {
            for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
            where hiddenPrefixes.contains(where: { name.hasPrefix($0) }) {
                try? fm.removeItem(at: directory.appendingPathComponent(name, isDirectory: false))
            }
        }
    }

    private static func isOwnedByLiveInstall(_ staging: URL) -> Bool {
        let owner = staging.appendingPathComponent(stagingOwnerName, isDirectory: false)
        let fd = open(owner.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    private final class StagingOwners: @unchecked Sendable {
        private let lock = NSLock()
        private var fds: [String: Int32] = [:]
        func insert(_ fd: Int32, for path: String) { lock.withLock { fds[path] = fd } }
        func remove(for path: String) -> Int32? { lock.withLock { fds.removeValue(forKey: path) } }
    }

    private static let stagingOwners = StagingOwners()

    // MARK: Publish

    /// Publishes a verified staged executable under the lock:
    ///
    /// 1. hard-link the current `bin/<name>` to `previous/.<name>.incoming-*`;
    /// 2. `rename(2)` the staged file over `bin/<name>`;
    /// 3. write the manifest; if that fails, put the old binary back from the kept link (or
    ///    remove the new one if there was none), so bin/ and the manifest stay consistent;
    /// 4. the kept link replaces `previous/<name>`.
    ///
    /// On failure bin/, previous/ and the manifest are left as they were.
    public func commit(stagedExecutable: URL, spec: ManagedComponentSpec, record: ManagedComponentRecord) throws {
        try withExclusiveAccess {
            try commitLocked(stagedExecutable: stagedExecutable, spec: spec, record: record)
        }
    }

    private func commitLocked(stagedExecutable: URL, spec: ManagedComponentSpec, record: ManagedComponentRecord) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: previousDirectory, withIntermediateDirectories: true)
        let destination = installedExecutableURL(for: spec)
        let previous = previousExecutableURL(for: spec)
        let hadCurrent = Self.itemExists(destination)

        let oldManifest = try loadManifestForUpdate()
        // Another process may have published this very build while we
        // downloaded it. Swapping again would push the real previous version
        // out, so rollback would go from X to X.
        if hadCurrent,
           let current = oldManifest.currentRecord(spec.id),
           current.version == record.version, current.sha256 == record.sha256,
           (try? ASRModelStore.sha256(of: destination)) == record.sha256 {
            try? fm.removeItem(at: stagedExecutable)
            return
        }
        var manifest = oldManifest
        if hadCurrent {
            // A current file without a record (unreadable manifest) leaves previous unrecorded,
            // so rollback refuses it instead of trusting an unknown binary.
            manifest.setPrevious(oldManifest.currentRecord(spec.id), for: spec.id)
        }
        manifest.setCurrent(record, for: spec.id)

        // 1. Keep the current executable under a temporary name inside previous/.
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
        // 2. Atomically replace bin/<name>.
        guard Darwin.rename(stagedExecutable.path, destination.path) == 0 else {
            let reason = String(cString: strerror(errno))
            if let incoming { try? fm.removeItem(at: incoming) }
            throw ManagedComponentStoreError.commitFailed("could not publish: \(reason)")
        }
        // 3. Manifest; on failure restore the old binary so bin/ matches the old manifest.
        do {
            try writeManifest(manifest)
        } catch {
            var restoreProblem = ""
            if let incoming {
                if Darwin.rename(incoming.path, destination.path) != 0 {
                    restoreProblem = " (and the old version could not be restored: \(String(cString: strerror(errno))))"
                }
            } else if unlink(destination.path) != 0 {
                restoreProblem = " (and the new file could not be removed: \(String(cString: strerror(errno))))"
            }
            throw ManagedComponentStoreError.commitFailed("could not write the manifest: \(error)\(restoreProblem)")
        }
        // 4. The kept copy atomically replaces the older previous/<name>.
        if let incoming, Darwin.rename(incoming.path, previous.path) != 0 {
            try? fm.removeItem(at: incoming)
            // previous/<name> still holds the older file: forget its record rather than lie.
            manifest.setPrevious(nil, for: spec.id)
            try? writeManifest(manifest)
        }
    }

    /// Restores `previous/<name>` into bin/ after re-checking its SHA-256, under the lock. The
    /// replaced current version becomes the new previous, so a rollback can itself be undone.
    /// If the manifest cannot be written, bin/ and previous/ are put back as they were.
    @discardableResult
    public func rollback(spec: ManagedComponentSpec) throws -> ManagedComponentRecord {
        try withExclusiveAccess {
            try rollbackLocked(spec: spec)
        }
    }

    private func rollbackLocked(spec: ManagedComponentSpec) throws -> ManagedComponentRecord {
        let fm = FileManager.default
        var manifest = try loadManifestForUpdate()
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

        // Keep the current executable, and a link to the previous one inside bin/, so the swap
        // is a single rename and can be undone if the manifest write fails.
        var keptCurrent: URL?
        if Self.itemExists(destination) {
            let temp = previousDirectory.appendingPathComponent(".\(spec.executableName).rollback-\(UUID().uuidString)")
            try Self.linkOrCopy(destination, to: temp)
            keptCurrent = temp
        }
        let restoring = binDirectory.appendingPathComponent(".\(spec.executableName).rollback-\(UUID().uuidString)")
        do {
            try Self.linkOrCopy(previous, to: restoring)
        } catch {
            if let keptCurrent { try? fm.removeItem(at: keptCurrent) }
            throw ManagedComponentStoreError.commitFailed("could not restore: \(error)")
        }
        guard Darwin.rename(restoring.path, destination.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? fm.removeItem(at: restoring)
            if let keptCurrent { try? fm.removeItem(at: keptCurrent) }
            throw ManagedComponentStoreError.commitFailed("could not restore: \(reason)")
        }
        let oldCurrent = manifest.currentRecord(spec.id)
        manifest.setCurrent(previousRecord, for: spec.id)
        manifest.setPrevious(keptCurrent != nil ? oldCurrent : nil, for: spec.id)
        do {
            try writeManifest(manifest)
        } catch {
            if let keptCurrent {
                _ = Darwin.rename(keptCurrent.path, destination.path)
            } else {
                _ = unlink(destination.path)
            }
            throw ManagedComponentStoreError.commitFailed("could not write the manifest: \(error)")
        }
        if let keptCurrent {
            if Darwin.rename(keptCurrent.path, previous.path) != 0 {
                try? fm.removeItem(at: keptCurrent)
                manifest.setPrevious(nil, for: spec.id)
                try? writeManifest(manifest)
            }
        } else {
            // Nothing to keep: the restored file stays only in bin/.
            try? fm.removeItem(at: previous)
        }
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

    private static let timestampStyle = Date.ISO8601FormatStyle(
        dateSeparator: .omitted,
        dateTimeSeparator: .standard,
        timeSeparator: .omitted,
        timeZone: TimeZone(identifier: "UTC")!
    )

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
