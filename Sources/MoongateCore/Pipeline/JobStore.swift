import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The serial owner of `jobs.json`, which sits next to `library.json`. It holds the
/// started, unfinished pipeline tasks (see `JobRecord`) and changes often, so it is a file
/// of its own rather than part of the library.
///
/// - Writes go to a temporary file in the same folder and replace the old file, so an
///   interrupted write never leaves half a file.
/// - Fields this version does not know are kept when it writes the same job again.
/// - A file with a newer `schemaVersion` is never written, and nothing is resumed from it.
/// - A file that cannot be read is moved aside (`jobs.corrupt-….json`), never deleted.
public actor JobStore {
    public nonisolated let directory: URL
    public nonisolated let fileURL: URL
    /// Lets a graceful quit drop every record synchronously (see `discardAllNow()`).
    nonisolated let gate = JobStoreGate()

    /// Where a damaged file was moved, if this store moved one.
    public private(set) var damagedFileURL: URL?

    /// The open `jobs.json.lock` this process holds an exclusive `flock` on, or -1. The
    /// kernel drops the lock when the process ends, even on a force quit or a crash.
    private var ownershipDescriptor: Int32 = -1

    public struct Snapshot: Sendable {
        /// Records this version could decode.
        public var records: [JobRecord]
        /// Job ids whose record could not be decoded. Their items are treated as
        /// interrupted, as before job records existed.
        public var undecodableJobIDs: [UUID]
        /// The file was written by a newer version: kept as it is, nothing is resumed.
        public var isReadOnly: Bool

        public init(records: [JobRecord] = [], undecodableJobIDs: [UUID] = [], isReadOnly: Bool = false) {
            self.records = records
            self.undecodableJobIDs = undecodableJobIDs
            self.isReadOnly = isReadOnly
        }
    }

    public init(directory: URL, fileName: String = "jobs.json") {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(fileName)
    }

    deinit {
        #if canImport(Darwin)
        if ownershipDescriptor >= 0 { close(ownershipDescriptor) }
        #endif
    }

    // MARK: - Ownership

    /// Only one running copy of the app may resume or record jobs: two copies on the same
    /// library would run the same job twice (two writers on one `.part`, a paid stage
    /// paid twice) and overwrite each other's records.
    public nonisolated var ownershipLockURL: URL {
        directory.appendingPathComponent("jobs.json.lock")
    }

    /// Takes the jobs file for this process. False while another running copy of the app
    /// holds it (or the lock cannot be opened): this copy then neither resumes nor records.
    public func claimOwnership() -> Bool {
        guard ownershipDescriptor < 0 else { return true }
        #if canImport(Darwin)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // O_CLOEXEC: a child (yt-dlp, ffmpeg) must not inherit the lock and keep it after
        // this app has gone.
        let descriptor = open(ownershipLockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            DiagnosticLog.shared.error("jobs.json.lock could not be opened (errno \(errno))", category: "jobs")
            return false
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return false
        }
        ownershipDescriptor = descriptor
        return true
        #else
        return true
        #endif
    }

    /// Gives the jobs file up (tests; the kernel does it when the process ends).
    public func releaseOwnership() {
        #if canImport(Darwin)
        guard ownershipDescriptor >= 0 else { return }
        close(ownershipDescriptor)
        ownershipDescriptor = -1
        #endif
    }

    // MARK: - Reading

    public func load() -> Snapshot {
        let document = readDocument()
        guard !document.isReadOnly else { return Snapshot(isReadOnly: true) }
        var snapshot = Snapshot()
        let decoder = Self.decoder()
        for raw in document.jobs {
            guard JSONSerialization.isValidJSONObject(raw),
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let record = try? decoder.decode(JobRecord.self, from: data) else {
                if let id = (raw["id"] as? String).flatMap(UUID.init(uuidString:)) {
                    snapshot.undecodableJobIDs.append(id)
                }
                continue
            }
            snapshot.records.append(record)
        }
        return snapshot
    }

    // MARK: - Writing

    /// Makes the file hold exactly `records` (jobs not listed are removed). Returns false
    /// when nothing was written: the file belongs to a newer version, or a graceful quit
    /// already discarded the records.
    @discardableResult
    public func replaceAll(_ records: [JobRecord]) throws -> Bool {
        let document = readDocument()
        guard !document.isReadOnly else { return false }
        let encoder = Self.encoder()
        let knownKeys = Set(JobRecord.CodingKeys.allCases.map(\.stringValue))
        var existingByID: [String: [String: Any]] = [:]
        for raw in document.jobs {
            if let id = raw["id"] as? String { existingByID[id] = raw }
        }
        var jobs: [[String: Any]] = []
        for record in records {
            let data = try encoder.encode(record)
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let previous = existingByID[record.id.uuidString] {
                for (key, value) in previous where !knownKeys.contains(key) && object[key] == nil {
                    object[key] = value
                }
            }
            jobs.append(object)
        }
        var top = document.top.filter { $0.key != Self.schemaKey && $0.key != Self.jobsKey }
        top[Self.schemaKey] = JobRecord.currentSchemaVersion
        top[Self.jobsKey] = jobs
        let data = try JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .sortedKeys])
        return try gate.ifOpen { try Self.writeAtomically(data, to: fileURL) }
    }

    /// A graceful quit: drops every record except `keeping` (tasks that wait for Continue
    /// before a paid stage; they are not running, so the quit does not cancel them) and
    /// every writer lock. Synchronous so it can run while the app terminates; later writes
    /// from this process are ignored. A file a newer version wrote is left alone.
    public nonisolated func discardAllNow(keeping: [JobRecord] = []) {
        gate.close {
            if let data = try? Data(contentsOf: fileURL),
               let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let schema = top[Self.schemaKey] as? Int,
               schema > JobRecord.currentSchemaVersion {
                return
            }
            try? FileManager.default.removeItem(at: lockDirectory)
            let encoder = Self.encoder()
            guard !keeping.isEmpty,
                  let jobs = try? keeping.map({ record -> Any in
                      try JSONSerialization.jsonObject(with: encoder.encode(record))
                  }),
                  let data = try? JSONSerialization.data(
                      withJSONObject: [Self.schemaKey: JobRecord.currentSchemaVersion, Self.jobsKey: jobs] as [String: Any],
                      options: [.prettyPrinted, .sortedKeys]
                  ) else {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }
            do {
                try Self.writeAtomically(data, to: fileURL)
            } catch {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    // MARK: - Writer locks

    /// One small file per job naming the process that writes its files, so a resumed run
    /// never starts a second writer on the same `.part` while an orphaned one still runs.
    public nonisolated var lockDirectory: URL {
        directory.appendingPathComponent("jobs.locks", isDirectory: true)
    }

    // MARK: - File

    private nonisolated static let schemaKey = "schemaVersion"
    private nonisolated static let jobsKey = "jobs"

    private struct Document {
        var top: [String: Any] = [:]
        var jobs: [[String: Any]] = []
        var isReadOnly = false
    }

    private func readDocument() -> Document {
        guard let data = try? Data(contentsOf: fileURL) else { return Document() }
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let schema = top[Self.schemaKey] as? Int,
              let jobs = top[Self.jobsKey] as? [Any] else {
            moveDamagedFileAside()
            return Document()
        }
        if schema > JobRecord.currentSchemaVersion {
            return Document(top: top, jobs: [], isReadOnly: true)
        }
        return Document(top: top, jobs: jobs.compactMap { $0 as? [String: Any] })
    }

    private func moveDamagedFileAside() {
        let backup = directory.appendingPathComponent(
            "jobs.corrupt-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json"
        )
        do {
            try FileManager.default.moveItem(at: fileURL, to: backup)
            damagedFileURL = backup
        } catch {
            DiagnosticLog.shared.error("jobs.json could not be moved aside: \(error.localizedDescription)", category: "jobs")
        }
    }

    /// Writes `data` to a temporary file beside `fileURL` (owner-only) and moves it into place.
    nonisolated static func writeAtomically(_ data: Data, to fileURL: URL) throws {
        let fileManager = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporaryURL = directory.appendingPathComponent(".jobs-\(UUID().uuidString).tmp")
        #if os(Windows)
        let attributes: [FileAttributeKey: Any]? = nil
        #else
        let attributes: [FileAttributeKey: Any]? = [.posixPermissions: 0o600]
        #endif
        guard fileManager.createFile(atPath: temporaryURL.path, contents: data, attributes: attributes) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            if fileManager.fileExists(atPath: fileURL.path) {
                _ = try fileManager.replaceItemAt(fileURL, withItemAt: temporaryURL)
            } else {
                try fileManager.moveItem(at: temporaryURL, to: fileURL)
            }
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
    }

    nonisolated static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    nonisolated static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

/// Serializes file writes with the synchronous discard of a graceful quit.
final class JobStoreGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    /// Runs `body` unless the store was closed; false when it was.
    @discardableResult
    func ifOpen(_ body: () throws -> Void) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        try body()
        return true
    }

    func close(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        body()
    }
}
