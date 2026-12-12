import Foundation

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
        return try gate.ifOpen { try writeAtomically(data) }
    }

    /// Drops every record and writer lock (a graceful quit cancels its tasks, so there is
    /// nothing to resume). Synchronous so it can run while the app terminates; later
    /// writes from this process are ignored.
    public nonisolated func discardAllNow() {
        gate.close {
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: lockDirectory)
        }
    }

    // MARK: - Writer locks

    /// One small file per job naming the process that writes its files, so a resumed run
    /// never starts a second writer on the same `.part` while an orphaned one still runs.
    public nonisolated var lockDirectory: URL {
        directory.appendingPathComponent("jobs.locks", isDirectory: true)
    }

    // MARK: - File

    private static let schemaKey = "schemaVersion"
    private static let jobsKey = "jobs"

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

    private func writeAtomically(_ data: Data) throws {
        let fileManager = FileManager.default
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
