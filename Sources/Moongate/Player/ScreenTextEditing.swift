import Foundation
import MoongateCore

/// What the screen text list may do to the on-screen translations and the
/// term glosses: whether they can be edited now, and how an edit is applied.
struct ScreenTextEditing {
    /// Why the screen text cannot be edited now.
    enum Lock: Equatable {
        /// A task or an export uses the files; it will end.
        case busy
        /// The subtitle times are being put back on the video's clock, which
        /// moves the glosses to their cues' new starts; it will end.
        case retiming
        /// The video is not in a library that can be written to.
        case unavailable

        /// What a disabled control says about itself, as a string table
        /// key. Only waiting helps with `busy` and `retiming`; `unavailable`
        /// has its own notice in the window and nothing to wait for.
        var helpKey: String? {
            switch self {
            case .busy: L.ScreenText.editBusy
            case .retiming: L.Revisions.retiming
            case .unavailable: nil
            }
        }
    }

    /// Nil when edits are possible.
    var lock: Lock?
    var apply: (ScreenTextEdit) -> Void

    var canEdit: Bool { lock == nil }

    static let readOnly = ScreenTextEditing(lock: .unavailable) { _ in }

    static func lock(isTaskActive: Bool, isExporting: Bool, isUnsaved: Bool, isRetiming: Bool = false) -> Lock? {
        if isUnsaved { return .unavailable }
        if isTaskActive || isExporting { return .busy }
        return isRetiming ? .retiming : nil
    }
}

/// The file a screen text document was read from: a version's screen text
/// file. An edited document is written back only there.
struct ScreenTextOrigin: Sendable, Equatable {
    let versionID: UUID
    let url: URL

    init(versionID: UUID, url: URL) {
        self.versionID = versionID
        self.url = url.standardizedFileURL
    }

    /// Nil when the version has no place for screen text.
    init?(_ source: SubtitleSource) {
        guard let url = source.screenTextURL else { return nil }
        self.init(versionID: source.version.id, url: url)
    }

    /// Where a document read from `origin` may be saved now that the item's
    /// subtitle comes from `source`: nil when it was read from another
    /// version or file (the video was processed again meanwhile), so an old
    /// document never replaces a new one.
    static func saveURL(for origin: ScreenTextOrigin?, in source: SubtitleSource?) -> URL? {
        guard let origin, let current = source.flatMap(ScreenTextOrigin.init), origin == current else { return nil }
        return current.url
    }
}

/// Editing the screen text in the player's list. The rules live in
/// `ScreenTextEdit` (what an edit does) and `ScreenTextEditSave` (what is
/// written); this connects them to the library.
extension LibraryWorkspaceModel {
    /// Edits are refused while a task or an export uses the files, or the clock
    /// repair rewrites them (a save from the document read before would put the
    /// glosses back on the old cue starts). A subtitle correction being saved
    /// does not stand in the way: it writes other files.
    func screenTextEditLock(itemID: UUID) -> ScreenTextEditing.Lock? {
        ScreenTextEditing.lock(
            isTaskActive: processing(for: itemID)?.state.isActive == true,
            isExporting: exportJob(for: itemID) != nil,
            isUnsaved: isUnsaved(itemID) || accessProblem != nil,
            isRetiming: retimingSubtitleItemIDs.contains(itemID)
        )
    }

    /// Writes the edited screen text over its file off the main thread, then
    /// marks a burned video made earlier as lacking the change. False when
    /// the file was not written; the reason is said in a notice. `origin` is
    /// the file `document` was read from: it is written nowhere else.
    func saveScreenText(_ document: ScreenTextDocument, itemID: UUID, origin: ScreenTextOrigin?) async -> Bool {
        if let lock = screenTextEditLock(itemID: itemID) {
            showToast(CoreL10n.t(lock.helpKey ?? L.Library.cannotOpen), style: .warning)
            return false
        }
        let source = subtitleSource(for: itemID)
        guard let source, let url = ScreenTextOrigin.saveURL(for: origin, in: source) else {
            showToast(CoreL10n.t(source?.screenTextURL == nil ? L.ScreenText.editUnavailable : L.ScreenText.editOutdated), style: .warning)
            return false
        }
        guard libraryAcceptsChanges() else { return false }
        let versionID = source.version.id
        let result = await Task.detached(priority: .userInitiated) {
            Result { try ScreenTextEditSave.write(document, to: url) }
        }.value
        if case .failure(let error) = result {
            DiagnosticLog.shared.error("screen text edit could not be saved: \(error.localizedDescription)", category: "revisions")
            showToast(CoreL10n.t(L.Revisions.saveFailed), style: .warning)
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
