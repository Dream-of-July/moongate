import Foundation
import MoongateCore

/// M3c: correcting subtitles in the transcript. The rules live in
/// `SubtitleDocument` (revisions), `SubtitleRevisionFiles` (what is written)
/// and `SubtitleRevisionSave` (one save); this connects them to the library.
extension LibraryWorkspaceModel {
    /// Corrections are refused while a task or an export uses the files.
    func canEditSubtitles(itemID: UUID) -> Bool {
        SubtitleRevisionSave.canEdit(
            isTaskActive: processing(for: itemID)?.state.isActive == true,
            isExporting: exportJob(for: itemID) != nil,
            isUnsaved: isUnsaved(itemID) || accessProblem != nil,
            isSaving: revisingSubtitleItemIDs.contains(itemID)
        )
    }

    /// A burned video of the current version that lacks the latest corrections.
    func burnedVideoLacksRevisions(itemID: UUID) -> Bool {
        guard let version = libraryItem(id: itemID)?.latestVersion, version.subtitlesRevisedAt != nil else { return false }
        let root = version.root(default: ViewModel.appDownloadsDirectory)
        return SubtitleRevisionMark.burnIsStale(version, fileDate: SubtitleRevisionSave.fileDate(root: root))
    }

    /// Saves one correction: the subtitle file and the document on disk, then
    /// the record. A caller supplies the exact subtitle drawn in the player;
    /// a changed selection asks it to reread instead of editing a fallback.
    func reviseSubtitles(
        _ change: SubtitleRevisionChange,
        itemID: UUID,
        presented: LoadedSubtitleDocument,
        completion: @escaping @MainActor (SubtitleRevisionSave.DisplayResult) -> Void
    ) {
        guard let item = libraryItem(id: itemID) else { return completion(.unchanged) }
        guard canEditSubtitles(itemID: itemID) else {
            let retiming = retimingSubtitleItemIDs.contains(itemID)
            showToast(CoreL10n.t(retiming ? L.Revisions.retiming : L.Revisions.busy), style: .warning)
            return completion(.unchanged)
        }
        guard libraryAcceptsChanges() else { return completion(.unchanged) }
        revisingSubtitleItemIDs.insert(itemID)
        let root = ViewModel.appDownloadsDirectory
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try SubtitleRevisionSave.write(change, item: item, root: root, expectedDisplayed: presented) }
            }.value
            guard let self else { return }
            defer { self.revisingSubtitleItemIDs.remove(itemID) }
            let written: SubtitleRevisionSave.Written
            switch result {
            case .success(let value):
                written = value
            case .failure(SubtitleRevisionSave.Failure.unchanged):
                return completion(.unchanged)
            case .failure(SubtitleRevisionSave.Failure.sourceChanged):
                self.showToast(CoreL10n.t(L.Revisions.cueMoved), style: .warning)
                return completion(.reread)
            case .failure(SubtitleRevisionSave.Failure.cueMoved):
                self.showToast(CoreL10n.t(L.Revisions.cueMoved), style: .warning)
                return completion(.unchanged)
            case .failure(SubtitleRevisionSave.Failure.unavailable):
                self.showToast(CoreL10n.t(L.Revisions.unavailable), style: .warning)
                return completion(.unchanged)
            case .failure(SubtitleRevisionSave.Failure.blank):
                self.showToast(CoreL10n.t(L.Revisions.blankField), style: .warning)
                return completion(.unchanged)
            case .failure(let error):
                DiagnosticLog.shared.error("subtitle edit could not be saved: \(error.localizedDescription)", category: "revisions")
                self.showToast(CoreL10n.t(L.Revisions.saveFailed), style: .warning)
                return completion(.unchanged)
            }
            // The files carry the correction now; show it even if the record
            // below cannot be written. A VTT kept as downloaded needs no word:
            // the edit is on screen either way.
            completion(written.nextDisplayed.map(SubtitleRevisionSave.DisplayResult.saved) ?? .reread)
            do {
                _ = try await self.store.mutate { library in
                    let versionRoot = library.items.first { $0.id == itemID }?
                        .versions.first { $0.id == written.versionID }?.root(default: root) ?? root
                    let fileDate = SubtitleRevisionSave.fileDate(root: versionRoot)
                    guard let index = library.items.firstIndex(where: { $0.id == itemID }),
                          let recorded = try SubtitleRevisionSave.record(
                              written, in: library.items[index], root: root, fileDate: fileDate
                          ) else { return }
                    library.items[index] = recorded
                }
                try await self.reloadLibrary()
            } catch {
                self.libraryOperationFailed(error)
            }
        }
    }
}
