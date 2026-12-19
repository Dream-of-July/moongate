import Foundation
import MoongateCore

/// One correction the person asks for in the transcript.
enum SubtitleRevisionChange: Equatable, Sendable {
    /// New text for a cue; nil (or unchanged) leaves that language as produced.
    case edit(SubtitleDocument.CueKey, original: String?, translation: String?)
    case restore(SubtitleDocument.CueKey)
    case restoreAll
}

/// Saving a correction: read the current version's subtitle, apply the
/// change, write the subtitle file and the document, then the record. Kept
/// apart from the workspace model so it is tested on a temporary folder.
enum SubtitleRevisionSave {
    enum Failure: Error, Equatable {
        /// No subtitle could be read for the current version.
        case unavailable
        /// The cue the person edited is not where it was (the subtitle
        /// changed meanwhile).
        case cueMoved
        /// The live resolver no longer picks the exact displayed subtitle.
        case sourceChanged
        /// Nothing to save.
        case unchanged
        /// A field was emptied. Blank is never a correction, and it must not
        /// quietly undo an earlier one either: going back is 还原's job.
        case blank
    }

    enum DisplayResult {
        case unchanged
        case saved(LoadedSubtitleDocument)
        case reread
    }

    /// What was written, to record and to show.
    struct Written: Equatable, Sendable {
        let versionID: UUID
        let document: SubtitleDocument
        let outcome: SubtitleRevisionFiles.Outcome
        /// The earliest first correction before this change.
        let earliestBefore: Date?
        let savedAt: Date
        /// When the version's on-screen text or glosses were last edited by
        /// the person, if they carry such edits: a burned video made before
        /// then lacks them, whatever this save does to the cues.
        var screenTextEditedAt: Date? = nil
        /// Minted only by rereading the exact file this correction wrote.
        var nextDisplayed: LoadedSubtitleDocument? = nil
    }

    /// Whether the transcript may be edited now: no task or export runs on
    /// the item (they read or write these files), it is saved in the library,
    /// and no other correction is being written.
    static func canEdit(isTaskActive: Bool, isExporting: Bool, isUnsaved: Bool, isSaving: Bool) -> Bool {
        !isTaskActive && !isExporting && !isUnsaved && !isSaving
    }

    /// The document after `change`, and the cues whose text changed.
    static func apply(_ change: SubtitleRevisionChange, to document: SubtitleDocument, at date: Date) throws
        -> (document: SubtitleDocument, changed: Set<Int>) {
        var revised = document
        switch change {
        case .edit(let key, let original, let translation):
            guard let index = revised.index(of: key) else { throw Failure.cueMoved }
            if isBlank(original) || isBlank(translation) { throw Failure.blank }
            guard revised.revise(key, original: original, translation: translation, at: date) else {
                throw Failure.unchanged
            }
            return (revised, [index])
        case .restore(let key):
            guard let index = revised.index(of: key) else { throw Failure.cueMoved }
            guard revised.restore(key) else { throw Failure.unchanged }
            return (revised, [index])
        case .restoreAll:
            let changed = revised.restoreAll()
            guard !changed.isEmpty else { throw Failure.unchanged }
            return (revised, changed)
        }
    }

    /// A field that was given but holds nothing but whitespace.
    static func isBlank(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Reads the latest version's subtitle, applies `change` and writes the
    /// files. Runs off the main thread.
    static func write(
        _ change: SubtitleRevisionChange,
        item: MoongateCore.LibraryItem,
        root: URL,
        now: Date = Date(),
        expectedDisplayed: LoadedSubtitleDocument? = nil
    ) throws -> Written {
        guard let version = item.latestVersion else { throw Failure.unavailable }
        // `root` is the default folder; the version's own folder wins.
        let root = version.root(default: root)
        let resolve = { LibraryFileLocation.url(for: $0, root: root) }
        func pick() -> LoadedSubtitleDocument? { SubtitleRevisionFiles.load(for: version, resolve: resolve) }
        let selected = pick()
        if let expectedDisplayed, !sameRead(expectedDisplayed, selected) { throw Failure.sourceChanged }
        guard let loaded = selected else { throw Failure.unavailable }
        let earliest = loaded.document.earliestRevision
        let (document, changed) = try apply(change, to: loaded.document, at: now)
        func urls(_ role: LibraryArtifactRole) -> [URL] {
            version.artifacts.filter { $0.role == role }.compactMap(resolve)
        }
        let paths = SubtitleRevisionFiles.paths(
            for: loaded,
            translatedSubtitles: urls(.translatedSubtitle),
            sourceSubtitles: urls(.sourceSubtitle)
        )
        // The document is written inside the library folder only.
        guard LibraryArtifactRelinker.managedRelativePath(for: paths.sidecar, within: root) != nil else {
            throw Failure.unavailable
        }
        // Recheck at the synchronous write boundary; the paths below belong
        // to the matched receipt, never to a newly selected fallback.
        if let expectedDisplayed, !sameRead(expectedDisplayed, pick()) { throw Failure.sourceChanged }
        let outcome: SubtitleRevisionFiles.Outcome
        do {
            outcome = try SubtitleRevisionFiles.write(
                document, changed: changed, to: paths,
                requirePairedSRTToDescribe: expectedDisplayed?.origin == .sidecar ? expectedDisplayed?.document : nil
            )
        } catch SubtitleRevisionFiles.WriteFailure.pairedSubtitleChanged {
            throw Failure.sourceChanged
        }
        let next: LoadedSubtitleDocument?
        if expectedDisplayed != nil, let reread = pick(), reread.origin == .sidecar,
           reread.url.standardizedFileURL == outcome.paths.sidecar.standardizedFileURL, reread.document == document {
            next = reread
        } else {
            next = nil
        }
        // Read here, off the main thread, for `record`.
        let screenTextEditedAt = SubtitleSource.screenTextURL(for: version, root: root).flatMap {
            ScreenTextEditSave.outstandingEditDate(at: $0, load: SubtitleSource.loadScreenText(from:))
        }
        return Written(
            versionID: version.id, document: document, outcome: outcome, earliestBefore: earliest, savedAt: now,
            screenTextEditedAt: screenTextEditedAt, nextDisplayed: next
        )
    }

    private static func sameRead(_ displayed: LoadedSubtitleDocument, _ current: LoadedSubtitleDocument?) -> Bool {
        guard let current else { return false }
        return displayed.origin == current.origin && displayed.url.standardizedFileURL == current.url.standardizedFileURL
            && displayed.document == current.document
    }

    /// The item with the save recorded: the new subtitle document listed
    /// under the version, and the version's correction date. Nil when the
    /// version is gone.
    static func record(
        _ written: Written,
        in item: MoongateCore.LibraryItem,
        root: URL,
        fileDate: (LibraryArtifact) -> Date? = { _ in nil }
    ) throws -> MoongateCore.LibraryItem? {
        guard let index = item.versions.firstIndex(where: { $0.id == written.versionID }) else { return nil }
        var updated = item
        var version = updated.versions[index]
        let root = version.root(default: root)
        if let relativePath = LibraryArtifactRelinker.managedRelativePath(for: written.outcome.paths.sidecar, within: root),
           !version.artifacts.contains(where: { $0.relativePath == relativePath }) {
            let values = try? written.outcome.paths.sidecar.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            version.artifacts.append(try LibraryArtifact(
                role: .subtitleDocument,
                relativePath: relativePath,
                size: values?.fileSize.map(Int64.init),
                modifiedAt: values?.contentModificationDate
            ))
        }
        let recordedBefore = version.subtitlesRevisedAt
        version.subtitlesRevisedAt = SubtitleRevisionMark.revisedAt(
            after: written.document,
            earliestBefore: written.earliestBefore,
            version: version,
            now: written.savedAt,
            screenTextEditedAt: written.screenTextEditedAt,
            fileDate: fileDate
        )
        // A change recorded after this save was written (an on-screen text
        // edited meanwhile) is newer than anything this save knows.
        if let recordedBefore, recordedBefore > written.savedAt {
            version.subtitlesRevisedAt = max(version.subtitlesRevisedAt ?? recordedBefore, recordedBefore)
        }
        updated.versions[index] = version
        return updated
    }

    /// The file date of an artifact, for burned videos recorded without one.
    static func fileDate(root: URL) -> (LibraryArtifact) -> Date? {
        { artifact in
            LibraryFileLocation.url(for: artifact, root: root).flatMap(SubtitleDocument.modificationDate)
        }
    }
}
