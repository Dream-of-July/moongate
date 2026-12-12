import Foundation

/// Which job records to resume at launch. A record counts only while the library still
/// shows its version as the item's latest one and as active (or, for a task that waits for
/// Continue, as failed). Every other active item is marked interrupted, as before job
/// records existed.
public enum JobResumeSelection {
    public static func resumable(_ records: [JobRecord], in envelope: LibraryEnvelope) -> [JobRecord] {
        records.filter { record in
            guard let item = envelope.items.first(where: { $0.id == record.libraryItemID }),
                  let latest = item.latestVersion,
                  latest.id == record.libraryVersionID else { return false }
            let state = latest.processing.state
            if record.stage == .awaitingConfirmation {
                return record.awaitingConfirmation != nil && (state == .failed || state.isActive)
            }
            return state.isActive
        }
    }
}
