import MoongateCore
import SwiftUI

/// The context menu and "…" of one or several videos: in the grid, the list
/// and on the home page. Three groups: the task; the video's own page (查看详情,
/// for one video, since a click plays it), its information and files, Export
/// at the end; removal. It shows only what can be done now, as HIG asks of
/// context menus; the Video menu shows the same commands in fixed places and
/// disables the rest.
struct BrowseItemMenu: View {
    let actions: BrowseItemActions
    /// Whether a video's task failed on an outdated download component.
    var componentsOutdated: (UUID) -> Bool = { _ in false }
    /// The file Share… offers.
    var shareURL: (UUID) -> URL? = { _ in nil }
    let run: (BrowseItemEntry) -> Void
    @EnvironmentObject private var localizer: Localizer

    /// The entries the menu shows, in its groups. Disabled ones are left out,
    /// and so is the Export submenu when none of it can be made.
    static func groups(_ actions: BrowseItemActions) -> [[BrowseItemEntry]] {
        let usable = { (entries: [BrowseItemEntry]) in entries.filter(\.isEnabled) }
        let export = actions.export.contains(where: \.isEnabled) ? actions.export : []
        return [usable(actions.task), usable(actions.file) + export, usable(actions.removal)]
            .filter { !$0.isEmpty }
    }

    var body: some View {
        let groups = Self.groups(actions)
        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
            if index > 0 { Divider() }
            let export = group.filter { actions.export.contains($0) }
            ForEach(Array(group.filter { !export.contains($0) }.enumerated()), id: \.offset) { _, entry in
                item(entry)
            }
            if !export.isEmpty {
                BrowseExportMenu(entries: export, run: run)
            }
        }
    }

    @ViewBuilder
    private func item(_ entry: BrowseItemEntry) -> some View {
        let title = entry.title(localizer: localizer, componentsOutdated: componentsOutdated)
        if entry.command == .share, let id = entry.targets.first, let url = shareURL(id) {
            ShareLink(item: url) { Text(title) }
        } else if entry.command != .share {
            Button(title, role: entry.command == .moveToTrash ? .destructive : nil) {
                run(entry)
            }
        }
    }
}

/// The Export submenu: in the item menu and in the File menu.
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
