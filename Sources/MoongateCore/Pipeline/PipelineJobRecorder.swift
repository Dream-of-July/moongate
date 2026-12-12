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

    public init(store: JobStore, debounceSeconds: Double = 0.5) {
        self.store = store
        self.debounceNanoseconds = UInt64(max(0, debounceSeconds) * 1_000_000_000)
    }

    public func observe(_ items: [PipelineItem]) {
        latest = items
        guard pending == nil else { return }
        let delay = debounceNanoseconds
        pending = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: delay)) != nil else { return }
            await self?.writeLatest()
        }
    }

    /// Writes what the runner holds now, without waiting for the debounce.
    public func flush() async {
        pending?.cancel()
        await writeLatest()
    }

    /// A graceful quit cancels its tasks and keeps today's behaviour: nothing is resumed.
    public func discardForGracefulQuit() {
        pending?.cancel()
        pending = nil
        store.discardAllNow()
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
        let write = Task {
            await previous?.value
            do {
                try await store.replaceAll(records)
            } catch {
                DiagnosticLog.shared.error("jobs.json could not be written: \(error.localizedDescription)", category: "jobs")
            }
        }
        writeChain = write
        await write.value
    }

    private static func ignoringTime(_ record: JobRecord) -> JobRecord {
        var copy = record
        copy.updatedAt = Date(timeIntervalSince1970: 0)
        return copy
    }
}
