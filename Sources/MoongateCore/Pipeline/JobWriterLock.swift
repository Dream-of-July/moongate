import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// One running process, told apart from a later process that reuses its pid by its start
/// time and executable.
public struct ProcessIdentity: Codable, Equatable, Sendable {
    public var pid: Int32
    /// Microseconds since 1970 at which the process started.
    public var startTime: UInt64
    public var executablePath: String

    public init(pid: Int32, startTime: UInt64, executablePath: String) {
        self.pid = pid
        self.startTime = startTime
        self.executablePath = executablePath
    }

    /// The identity of a process that runs now, or nil when it does not (or cannot be read).
    public static func current(pid: Int32) -> ProcessIdentity? {
        #if canImport(Darwin)
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        let executable = length > 0 ? String(cString: path) : ""
        let start = UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec)
        return ProcessIdentity(pid: pid, startTime: start, executablePath: executable)
        #else
        return nil
        #endif
    }

    public static var currentProcess: ProcessIdentity? {
        current(pid: getpid())
    }

    /// The very process this identity named is still running.
    public var isRunning: Bool {
        ProcessIdentity.current(pid: pid) == self
    }
}

/// The lock file of one job: which app process ran it and which child process was
/// writing its files. Written when the writer starts, read before a resumed run starts
/// a writer of its own.
public struct JobWriterLock: Codable, Equatable, Sendable {
    public var owner: ProcessIdentity?
    public var writer: ProcessIdentity
    /// Writers that ran at the same time as `writer`: the 2K/4K playback conversion runs
    /// beside local recognition. nil (left out of the file) with a single writer, as
    /// before; builds that predate the key ignore it.
    public var otherWriters: [ProcessIdentity]?

    public init(owner: ProcessIdentity?, writer: ProcessIdentity, otherWriters: [ProcessIdentity]? = nil) {
        self.owner = owner
        self.writer = writer
        self.otherWriters = otherWriters?.isEmpty == true ? nil : otherWriters
    }

    /// Every writer the lock names, `writer` first.
    public var writers: [ProcessIdentity] { [writer] + (otherWriters ?? []) }

    /// The writers from an earlier app process that still run, `writer` first. Writers
    /// started by this very process are not orphans.
    public var orphanedWriters: [ProcessIdentity] {
        if let owner, owner == ProcessIdentity.currentProcess { return [] }
        return writers.filter(\.isRunning)
    }

    /// A writer from an earlier app process still runs: a second writer must not start.
    /// A writer started by this very process is not an orphan.
    public var hasOrphanedWriter: Bool {
        !orphanedWriters.isEmpty
    }

    /// Another copy of the app still runs this job.
    public var ownerIsAnotherRunningApp: Bool {
        guard let owner, owner != ProcessIdentity.currentProcess else { return false }
        return owner.isRunning
    }
}

extension JobStore {
    public nonisolated func lockURL(for jobID: UUID) -> URL {
        lockDirectory.appendingPathComponent("\(jobID.uuidString).json")
    }

    public func writeLock(_ lock: JobWriterLock, for jobID: UUID) throws {
        let data = try Self.encoder().encode(lock)
        let url = lockURL(for: jobID)
        try gate.ifOpen {
            // Owner-only, like jobs.json.
            try Self.writeAtomically(data, to: url)
        }
    }

    public func readLock(for jobID: UUID) -> JobWriterLock? {
        guard let data = try? Data(contentsOf: lockURL(for: jobID)) else { return nil }
        return try? Self.decoder().decode(JobWriterLock.self, from: data)
    }

    public func removeLock(for jobID: UUID) {
        try? FileManager.default.removeItem(at: lockURL(for: jobID))
    }

    /// Removes the locks of jobs that have no record any more.
    public func removeLocks(except jobIDs: Set<UUID>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: lockDirectory.path) else { return }
        for name in names where name.hasSuffix(".json") {
            if let id = UUID(uuidString: String(name.dropLast(5))), jobIDs.contains(id) { continue }
            try? FileManager.default.removeItem(at: lockDirectory.appendingPathComponent(name))
        }
    }
}
