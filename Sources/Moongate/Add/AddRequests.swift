import MoongateCore
import SwiftUI

/// Routes the app's "new download" requests to the add popover: ⌘N and
/// ⇧⌘V from the menu, the empty library's button, and "download again",
/// which leaves its link with the view model.
struct AddRequests: ViewModifier {
    @ObservedObject var model: ViewModel
    let adds: AddQueue
    let workspace: LibraryWorkspaceModel
    let present: (String?) -> Void

    func body(content: Content) -> some View {
        content
            .onAppear {
                let workspace = workspace
                adds.reportDuplicate = { [weak workspace] count in
                    workspace?.showToast(CoreL10n.t(L.Main.batchDuplicateCount, count))
                }
                // Asked for while the window was not there yet.
                if AppWorkspaceCommand.pendingNewDownloadRequest {
                    AppWorkspaceCommand.pendingNewDownloadRequest = false
                    present(takeCarriedLinks())
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AppWorkspaceCommand.newDownloadRequested)) { _ in
                AppWorkspaceCommand.pendingNewDownloadRequest = false
                present(takeCarriedLinks())
            }
            .onReceive(NotificationCenter.default.publisher(for: AppWorkspaceCommand.pasteLinksRequested)) { _ in
                AppWorkspaceCommand.pendingNewDownloadRequest = false
                // Passed explicitly so an open popover takes them too.
                present(model.clipboardLinksForNewDownload())
            }
    }

    /// Links handed over for the old sheet, such as "download again". Only
    /// the links are taken: the subtitle choice is made in the popover.
    private func takeCarriedLinks() -> String? {
        guard let carried = model.newDownloadCarryover else { return nil }
        model.consumeNewDownloadCarryover()
        return carried.text
    }
}
