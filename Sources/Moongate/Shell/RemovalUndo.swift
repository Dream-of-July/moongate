import MoongateCore
import SwiftUI

/// Edit > Undo (⌘Z) for "Remove from Library". The library keeps the last removal and
/// says while it can still be taken back; this keeps the window's undo manager in step
/// with that, so the menu, ⌘Z and the notice's Undo button all take back the same removal.
///
/// One removal is one undo step. The library only remembers the last removal, so there
/// is never more than one step, and it goes away once the removal can no longer be taken
/// back: undone from the notice, the notice closed, or the files moved to the Trash.
@MainActor
enum RemovalUndo {
    /// - Parameters:
    ///   - isAvailable: the library can still take the last removal back.
    ///   - target: what the step belongs to in the undo manager; the library model.
    ///   - undo: takes the last removal back.
    static func update(
        isAvailable: Bool,
        target: AnyObject,
        in manager: UndoManager?,
        actionName: String,
        undo: @escaping @MainActor () -> Void
    ) {
        guard let manager else { return }
        // Never two steps for one removal, and none for a removal that is settled. The
        // undo manager drops a step it emptied, as long as no other step is being
        // recorded in the same event.
        manager.removeAllActions(withTarget: target)
        guard isAvailable else { return }
        manager.registerUndo(withTarget: target) { _ in
            MainActor.assumeIsolated { undo() }
        }
        manager.setActionName(actionName)
    }
}

/// Registers the library's last removal with the window's undo manager for as long as it
/// can be taken back.
struct RemovalUndoSupport: ViewModifier {
    @ObservedObject var workspace: LibraryWorkspaceModel
    @Environment(\.undoManager) private var undoManager
    @EnvironmentObject private var localizer: Localizer

    func body(content: Content) -> some View {
        content.onChange(of: workspace.undoRemovalAvailable, initial: true) { _, isAvailable in
            RemovalUndo.update(
                isAvailable: isAvailable,
                target: workspace,
                in: undoManager,
                actionName: localizer.t(L.Library.removeFromLibrary)
            ) { [weak workspace] in
                workspace?.undoRemoveFromLibrary()
            }
        }
    }
}
