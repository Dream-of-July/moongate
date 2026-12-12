import MoongateCore
import SwiftUI

/// The context menu of one or several videos in the grid and the list. It
/// shows only what applies; the Video menu shows the same commands in fixed
/// places and disables the rest.
struct BrowseItemMenu: View {
    let actions: BrowseItemActions
    /// Whether a video's task failed on an outdated download component.
    var componentsOutdated: (UUID) -> Bool = { _ in false }
    let run: (BrowseItemEntry) -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        // The Export submenu is its own group, between the file commands and removal.
        let groups = [actions.task, actions.file, actions.export, actions.removal].filter { !$0.isEmpty }
        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
            if index > 0 { Divider() }
            if group == actions.export {
                BrowseExportMenu(entries: group, run: run)
            } else {
                ForEach(Array(group.enumerated()), id: \.offset) { _, entry in
                    Button(
                        entry.title(localizer: localizer, componentsOutdated: componentsOutdated),
                        role: entry.command == .moveToTrash ? .destructive : nil
                    ) {
                        run(entry)
                    }
                    .disabled(!entry.isEnabled)
                }
            }
        }
    }
}

/// The Export submenu: in the item menu, on the toolbar and in the File menu.
struct BrowseExportMenu: View {
    let entries: [BrowseItemEntry]
    let run: (BrowseItemEntry) -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        Menu(localizer.t(L.Export.menu)) {
            BrowseExportMenuItems(entries: entries, run: run)
        }
        .disabled(!entries.contains(where: \.isEnabled))
    }
}

struct BrowseExportMenuItems: View {
    let entries: [BrowseItemEntry]
    let run: (BrowseItemEntry) -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
            Button(entry.command.title(localizer: localizer)) { run(entry) }
                .disabled(!entry.isEnabled)
        }
    }
}
