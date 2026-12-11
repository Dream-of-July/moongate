import MoongateCore
import SwiftUI

/// The actions for one video, shared by the list's context menu and the
/// detail's More menu so both always offer the same things.
struct LibraryItemMenu: View {
    let itemID: UUID
    @ObservedObject var workspace: LibraryWorkspaceModel
    let includesPrimaryAction: Bool
    let requestTrash: (UUID) -> Void
    /// How this window carries out the main action; opening a video differs.
    let perform: (LibraryWorkspaceModel.ItemAction) -> Void
    @EnvironmentObject private var localizer: Localizer

    init(
        itemID: UUID,
        workspace: LibraryWorkspaceModel,
        includesPrimaryAction: Bool,
        requestTrash: @escaping (UUID) -> Void,
        perform: ((LibraryWorkspaceModel.ItemAction) -> Void)? = nil
    ) {
        self.itemID = itemID
        self.workspace = workspace
        self.includesPrimaryAction = includesPrimaryAction
        self.requestTrash = requestTrash
        self.perform = perform ?? { workspace.perform($0, itemID: itemID) }
    }

    private var item: MoongateCore.LibraryItem? { workspace.item(for: itemID) }
    private var state: LibraryItemState? { workspace.processing(for: itemID)?.state }
    private var isActive: Bool { state?.isActive == true }

    private var hasVideo: Bool {
        item?.latestVersion?.artifacts.contains { $0.role == .video || $0.role == .renderedVideo } == true
    }

    /// Only a queued item with a live task behind it can still change options.
    private var hasEditableQueuedOptions: Bool {
        state?.isQueued == true && !workspace.isOrphanedQueuedRecord(itemID)
    }

    private var hasTaskActions: Bool {
        if includesPrimaryAction, workspace.primaryAction(for: itemID) != nil { return true }
        if workspace.canCancelTask(for: itemID) { return true }
        if workspace.offersSecondaryRetry(for: itemID) { return true }
        if hasEditableQueuedOptions { return true }
        return !isActive && hasVideo
    }

    var body: some View {
        if hasTaskActions {
            taskActions
            Divider()
        }
        fileActions
        Divider()
        removalActions
    }

    @ViewBuilder
    private var taskActions: some View {
        if includesPrimaryAction, let action = workspace.primaryAction(for: itemID) {
            Button(LibraryDisplay.actionTitle(action, localizer: localizer)) {
                perform(action)
            }
        }
        if workspace.offersSecondaryRetry(for: itemID) {
            Button(localizer.t(L.Common.retry)) {
                workspace.perform(.retry, itemID: itemID)
            }
        }
        if workspace.canCancelTask(for: itemID) {
            Button(localizer.t(L.Library.cancelDownload)) {
                workspace.cancelTask(for: itemID)
            }
        }
        if hasEditableQueuedOptions {
            Button(localizer.t(L.Library.changeOptions)) {
                workspace.showQueuedOptions(for: itemID)
            }
        } else if !isActive, hasVideo {
            Button(localizer.t(L.Library.reprocess)) {
                workspace.showReprocessOptions(for: itemID)
            }
        }
    }

    @ViewBuilder
    private var fileActions: some View {
        Button(localizer.t(L.Library.revealInFinder)) {
            workspace.revealInFinder(itemID: itemID)
        }
        .disabled(workspace.fileStatus(for: itemID).revealURL == nil)

        if workspace.copyableSourceLink(itemID: itemID) != nil {
            Button(localizer.t(L.Library.copySourceLink)) {
                workspace.copySourceLink(itemID: itemID)
            }
        }

        if item?.isPinned == true {
            Button(localizer.t(L.Library.unpin)) {
                workspace.setPinned(false, itemID: itemID)
            }
        } else {
            Button(localizer.t(L.Library.pin)) {
                workspace.setPinned(true, itemID: itemID)
            }
        }

        Button(localizer.t(L.Library.viewInfo)) {
            workspace.showInformation(for: itemID)
        }
    }

    @ViewBuilder
    private var removalActions: some View {
        Button(localizer.t(L.Library.removeFromLibrary)) {
            workspace.removeFromLibrary(itemID: itemID)
        }
        .disabled(!workspace.canRemoveFromLibrary(itemID: itemID))
        // Files a running task still writes to cannot go to the Trash.
        if !isActive {
            Button(localizer.t(L.Library.moveToTrashEllipsis), role: .destructive) {
                requestTrash(itemID)
            }
        }
    }
}
