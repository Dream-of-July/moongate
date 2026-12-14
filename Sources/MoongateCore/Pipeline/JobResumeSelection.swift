import Foundation

/// Which job records to resume at launch. A record counts only while the library still
/// shows its version as the item's latest one and as active (or, for a task that waits for
/// Continue, as failed; for one that waits for the person to pick its subtitles, as needing
/// attention). Every other active item is marked interrupted, as before job records existed.
public enum JobResumeSelection {
    public static func resumable(_ records: [JobRecord], in envelope: LibraryEnvelope) -> [JobRecord] {
        records.filter { record in
            guard let item = envelope.items.first(where: { $0.id == record.libraryItemID }),
                  let latest = item.latestVersion,
                  latest.id == record.libraryVersionID else { return false }
            let state = latest.processing.state
            if record.stage == .awaitingConfirmation {
                if record.awaitingConfirmation != nil {
                    return state == .failed || state.isActive
                }
                return record.isAwaitingSubtitleSourceChoice
                    && (state == .needsAttention || state == .failed || state.isActive)
            }
            return state.isActive
        }
    }
}

extension JobRecord {
    /// The task stopped before translating until the person says which subtitle to use
    /// (see `JobRecord.recordedStage`): no paid stage waits, and the video's own
    /// target-language subtitle is still undecided.
    public var isAwaitingSubtitleSourceChoice: Bool {
        stage == .awaitingConfirmation
            && awaitingConfirmation == nil
            && subtitleMode.requiresTranslation
            && request.downloadRequest.platformTargetUse == .ask
    }
}

/// The launch step that reads the last run's job records and resumes them.
public enum LastRunJobs {
    public enum Outcome: Equatable, Sendable {
        /// Done: these library versions were put back into the queue, and recording runs.
        case resumed(Set<UUID>)
        /// Another running copy of the app owns the jobs file: nothing is resumed or
        /// recorded, and its records are left alone.
        case ownedByAnotherCopy
        /// The library could not be opened, so it is unknown which records still count.
        /// The records are left as they are (nothing is recorded over them); try again
        /// once the library opens.
        case libraryUnavailable
    }

    /// Claims the jobs file, resumes what still counts (see `JobResumeSelection`), and only
    /// then lets the runner's recorder write: the records of the last run are never
    /// overwritten before they were read and acted on.
    @MainActor
    public static func resume(
        jobStore: JobStore,
        loadLibrary: () async throws -> LibraryEnvelope,
        runner: PipelineRunner
    ) async -> Outcome {
        guard await jobStore.claimOwnership() else {
            DiagnosticLog.shared.info("jobs.json belongs to another running copy of the app; not resuming", category: "jobs")
            return .ownedByAnotherCopy
        }
        let snapshot = await jobStore.load()
        var resumed: Set<UUID> = []
        if !snapshot.records.isEmpty {
            guard let envelope = try? await loadLibrary() else { return .libraryUnavailable }
            for record in JobResumeSelection.resumable(snapshot.records, in: envelope) {
                let lock = await jobStore.readLock(for: record.id)
                if runner.resume(record: record, writerLock: lock) {
                    resumed.insert(record.libraryVersionID)
                }
            }
        }
        runner.jobRecorder?.startRecording()
        return .resumed(resumed)
    }
}
