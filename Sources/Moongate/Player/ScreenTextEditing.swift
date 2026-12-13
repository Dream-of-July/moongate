import Foundation
import MoongateCore

/// What the screen text list may do to the on-screen translations and the
/// term glosses: whether they can be edited now, and how an edit is applied.
struct ScreenTextEditing {
    var canEdit: Bool
    var apply: (ScreenTextEdit) -> Void

    static let readOnly = ScreenTextEditing(canEdit: false) { _ in }
}

/// Editing the screen text in the player's list. The rules live in
/// `ScreenTextEdit` (what an edit does) and `ScreenTextEditSave` (what is
/// written); this connects them to the library.
extension LibraryWorkspaceModel {
    /// Edits are refused while a task or an export uses the files. A subtitle
    /// correction being saved does not stand in the way: it writes other files.
    func canEditScreenText(itemID: UUID) -> Bool {
        SubtitleRevisionSave.canEdit(
            isTaskActive: processing(for: itemID)?.state.isActive == true,
            isExporting: exportJob(for: itemID) != nil,
            isUnsaved: isUnsaved(itemID) || accessProblem != nil,
            isSaving: false
        )
    }

    /// Writes the edited screen text over its file off the main thread, then
    /// marks a burned video made earlier as lacking the change. False when
    /// the file was not written; the reason is said in a notice.
    func saveScreenText(_ document: ScreenTextDocument, itemID: UUID) async -> Bool {
        guard let source = subtitleSource(for: itemID), let url = source.screenTextURL else {
            showToast(CoreL10n.t(L.ScreenText.editUnavailable), style: .warning)
            return false
        }
        guard canEditScreenText(itemID: itemID) else {
            showToast(CoreL10n.t(L.ScreenText.editBusy), style: .warning)
            return false
        }
        guard libraryAcceptsChanges() else { return false }
        let versionID = source.version.id
        let result = await Task.detached(priority: .userInitiated) {
            Result { try ScreenTextEditSave.write(document, to: url) }
        }.value
        if case .failure(let error) = result {
            showToast(CoreL10n.t(L.Revisions.saveFailed, error.localizedDescription), style: .warning)
            return false
        }
        // The file carries the edit now, whatever becomes of the record.
        do {
            _ = try await store.mutate { library in
                guard let index = library.items.firstIndex(where: { $0.id == itemID }),
                      let recorded = ScreenTextEditSave.record(in: library.items[index], versionID: versionID) else { return }
                library.items[index] = recorded
            }
            try await reloadLibrary()
        } catch {
            libraryOperationFailed(error)
        }
        return true
    }
}
