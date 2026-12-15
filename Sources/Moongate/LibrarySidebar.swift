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
                label(.all, systemImage: "square.stack")
                    .tag(LibraryWorkspaceModel.SidebarDestination.all)
                label(.active, systemImage: "arrow.down.circle", badgeFilter: .active)
                    .contextMenu {
                        // A context menu offers only what can be done now.
                        if workspace.hasWaitingTasks {
                            Button(localizer.t(L.Library.startAll)) {
                                workspace.startAllWaitingTasks()
                            }
                        }
                    }
                    .tag(LibraryWorkspaceModel.SidebarDestination.active)
                label(.completed, systemImage: "checkmark.circle")
                    .tag(LibraryWorkspaceModel.SidebarDestination.completed)
                label(
                    .needsAttention,
                    systemImage: "exclamationmark.triangle",
                    badgeFilter: .needsAttention,
                    attentionTint: workspace.sidebarCount(for: .needsAttention) > 0
                )
                    .tag(LibraryWorkspaceModel.SidebarDestination.needsAttention)
                if workspace.sidebarCount(for: .pinned) > 0 || workspace.sidebarDestination == .pinned {
                    label(.pinned, systemImage: "pin")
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

    /// Only "In Progress" and "Needs Attention" carry a count: those are the
    /// numbers that change what you do next. "Needs Attention" turns its icon
    /// (never its text) orange while something is waiting on you.
    @ViewBuilder
    private func label(
        _ destination: LibraryWorkspaceModel.SidebarDestination,
        systemImage: String,
        badgeFilter: LibraryFilter? = nil,
        attentionTint: Bool = false
    ) -> some View {
        let title = LibraryDisplay.filterTitle(destination, localizer: localizer)
        let label = Label {
            Text(title)
        } icon: {
            if attentionTint {
                Image(systemName: systemImage).foregroundStyle(.orange)
            } else {
                Image(systemName: systemImage)
            }
        }
        if let filter = badgeFilter {
            label.badge(workspace.sidebarCount(for: filter))
        } else {
            label
        }
    }
}
