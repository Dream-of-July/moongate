import MoongateCore
import SwiftUI

/// The source list: a handful of smart groups with counts, then tags once
/// there are any. Cancelled and other items stay reachable under "All".
struct LibrarySidebar: View {
    @ObservedObject var workspace: LibraryWorkspaceModel
    @EnvironmentObject private var localizer: Localizer

    init(workspace: LibraryWorkspaceModel) {
        self.workspace = workspace
    }

    var body: some View {
        List(selection: $workspace.sidebarDestination) {
            Section(localizer.t(L.Library.title)) {
                label(.all, systemImage: "square.stack", filter: .all)
                    .tag(LibraryWorkspaceModel.SidebarDestination.all)
                label(.active, systemImage: "arrow.down.circle", filter: .active)
                    .contextMenu {
                        Button(localizer.t(L.Library.startAll)) {
                            workspace.startAllWaitingTasks()
                        }
                        .disabled(!workspace.hasWaitingTasks)
                    }
                    .tag(LibraryWorkspaceModel.SidebarDestination.active)
                label(.completed, systemImage: "checkmark.circle", filter: .completed)
                    .tag(LibraryWorkspaceModel.SidebarDestination.completed)
                label(.needsAttention, systemImage: "exclamationmark.triangle", filter: .needsAttention)
                    .tag(LibraryWorkspaceModel.SidebarDestination.needsAttention)
                if workspace.sidebarCount(for: .pinned) > 0 || workspace.sidebarDestination == .pinned {
                    label(.pinned, systemImage: "pin", filter: .pinned)
                        .tag(LibraryWorkspaceModel.SidebarDestination.pinned)
                }
            }

            if !workspace.availableTags.isEmpty {
                Section(localizer.t(L.Library.tags)) {
                    ForEach(workspace.availableTags) { tag in
                        Label(tag.name, systemImage: "tag")
                            .tag(LibraryWorkspaceModel.SidebarDestination.tag(tag.name))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel(localizer.t(L.Library.title))
    }

    private func label(
        _ destination: LibraryWorkspaceModel.SidebarDestination,
        systemImage: String,
        filter: LibraryFilter
    ) -> some View {
        Label(LibraryDisplay.filterTitle(destination, localizer: localizer), systemImage: systemImage)
            .badge(workspace.sidebarCount(for: filter))
    }
}
