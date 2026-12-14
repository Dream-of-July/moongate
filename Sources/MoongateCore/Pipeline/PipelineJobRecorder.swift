import Foundation

/// Feeds `jobs.json` from the runner's item changes. Only started, unfinished tasks are
/// recorded; a task that ends drops out. Writes are debounced and skipped when nothing a
/// resume needs has changed, so progress ticks never rewrite the file.
@MainActor
public final class PipelineJobRecorder {
    public let store: JobStore
    private let debounceNanoseconds: UInt64
    private var latest: [PipelineItem] = []
    private var pending: Task<Void, Never>?
    /// Writes run one after another, in the order they were made.
    private var writeChain: Task<Void, Never>?
    private var lastWritten: [JobRecord]?

    /// False until `startRecording()`: at launch the records of the last run must be read
    /// (and resumed) before anything may overwrite them.
    public private(set) var isRecording: Bool

    public init(store: JobStore, debounceSeconds: Double = 0.5, startsRecording: Bool = true) {
        self.store = store
        self.debounceNanoseconds = UInt64(max(0, debounceSeconds) * 1_000_000_000)
        self.isRecording = startsRecording
    }

    /// Begins writing, from the items the runner holds now.
    public func startRecording() {
        guard !isRecording else { return }
        isRecording = true
        observe(latest)
    }

    /// Stops writing (a pending write is dropped) until `startRecording()` again; changes
    /// meanwhile are only remembered. What `jobs.json` holds stays as it is.
    public func stopRecording() {
        pending?.cancel()
        pending = nil
        isRecording = false
    }

    public func observe(_ items: [PipelineItem]) {
        latest = items
        guard isRecording else { return }
        observeWriters(items)
        guard pending == nil else { return }
        let delay = debounceNanoseconds
        pending = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: delay)) != nil else { return }
            await self?.writeLatest()
        }
    }

    /// Writes what the runner holds now, without waiting for the debounce.
    public func flush() async {
        guard isRecording else { return }
        pending?.cancel()
        await writeLatest()
    }

    /// A graceful quit cancels its tasks and keeps today's behaviour: nothing running is
    /// resumed. A task that already waits for Continue before a paid stage is not running
    /// and keeps its record, so the next launch still offers Continue (and reuses what it
    /// already paid for) instead of a failure that names a Continue it no longer has.
    /// A copy of the app that never recorded (another copy owns the jobs) touches nothing.
    public func discardForGracefulQuit() {
        pending?.cancel()
        pending = nil
        guard isRecording else { return }
        let now = Date()
        let waiting = latest.compactMap { JobRecord(item: $0, now: now) }
            .filter { $0.stage == .awaitingConfirmation }
        store.discardAllNow(keeping: waiting)
    }

    private func writeLatest() async {
        pending = nil
        let now = Date()
        let records = latest.compactMap { JobRecord(item: $0, now: now) }
        let comparable = records.map(Self.ignoringTime)
        guard comparable != lastWritten else {
            await writeChain?.value
            return
        }
        lastWritten = comparable
        let previous = writeChain
        let store = store
        let ids = Set(records.map(\.id))
        let write = Task {
            await previous?.value
            do {
                // Not written (a newer version's file, or after a graceful quit): its
                // locks are not this process's to remove either.
                guard try await store.replaceAll(records) else { return }
            } catch {
                DiagnosticLog.shared.error("jobs.json could not be written: \(error.localizedDescription)", category: "jobs")
            }
            await store.removeLocks(except: ids)
        }
        writeChain = write
        await write.value
    }

    private static func ignoringTime(_ record: JobRecord) -> JobRecord {
        var copy = record
        copy.updatedAt = Date(timeIntervalSince1970: 0)
        return copy
    }

    // MARK: - Writer locks

    private var writerPIDs: [UUID: [Int32]] = [:]

    /// Notes which processes write a job's files as soon as they start, without the
    /// debounce: an orphan left by a force quit is found through this lock. A task runs
    /// two at once while its playback conversion runs beside recognition; both are noted.
    private func observeWriters(_ items: [PipelineItem]) {
        var seen = Set<UUID>()
        for item in items where JobRecord.recordedStage(of: item) != nil {
            seen.insert(item.id)
            let pids = item.control.currentPIDs
            guard !pids.isEmpty, writerPIDs[item.id] != pids else { continue }
            writerPIDs[item.id] = pids
            let identities = pids.compactMap { ProcessIdentity.current(pid: $0) }
            guard let writer = identities.first else { continue }
            let lock = JobWriterLock(
                owner: ProcessIdentity.currentProcess,
                writer: writer,
                otherWriters: Array(identities.dropFirst())
            )
            let store = store
            let id = item.id
            let previous = writeChain
            writeChain = Task {
                await previous?.value
                try? await store.writeLock(lock, for: id)
            }
        }
        writerPIDs = writerPIDs.filter { seen.contains($0.key) }
    }
}
