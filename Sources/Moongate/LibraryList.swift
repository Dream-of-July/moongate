import AppKit
import MoongateCore
import SwiftUI
import UniformTypeIdentifiers

/// The middle column: a native list of videos with selection, keyboard
/// commands and a context menu. The list stays in place when it is empty so
/// Paste and the context menu keep working; the empty state sits on top.
struct LibraryListColumn: View {
    @ObservedObject var workspace: LibraryWorkspaceModel
    let pasteLinks: () -> Void
    let requestTrash: (UUID) -> Void
    @EnvironmentObject private var localizer: Localizer

    init(
        workspace: LibraryWorkspaceModel,
        pasteLinks: @escaping () -> Void,
        requestTrash: @escaping (UUID) -> Void
    ) {
        self.workspace = workspace
        self.pasteLinks = pasteLinks
        self.requestTrash = requestTrash
    }

    var body: some View {
        list
            .overlay { emptyState.allowsHitTesting(false) }
            .navigationTitle(LibraryDisplay.filterTitle(workspace.sidebarDestination, localizer: localizer))
            .navigationSubtitle(subtitle)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        workspace.requestNewDownload()
                    } label: {
                        Label(localizer.t(L.Library.newDownload), systemImage: "plus")
                    }
                    .help(localizer.t(L.Library.newDownloadHelp))
                }
            }
    }

    private var subtitle: String {
        let count = workspace.projectedItems.count
        return count == 0 ? "" : localizer.t(L.Library.itemCount, count)
    }

    private var list: some View {
        List(selection: workspace.selectedItemBinding) {
            ForEach(workspace.projectedItems) { projected in
                LibraryVideoRow(
                    item: projected.item,
                    processing: workspace.processing(for: projected.id),
                    details: workspace.queueDetails(for: projected.id)
                )
                .tag(projected.id)
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: UUID.self) { ids in
            rowMenu(for: ids)
        } primaryAction: { ids in
            open(ids)
        }
        .onDeleteCommand {
            if let itemID = workspace.selectedItemID {
                workspace.removeFromLibrary(itemID: itemID)
            }
        }
        .onPasteCommand(of: [UTType.url, UTType.utf8PlainText, UTType.plainText]) { _ in
            pasteLinks()
        }
        .accessibilityLabel(localizer.t(L.Library.title))
    }

    @ViewBuilder
    private func rowMenu(for ids: Set<UUID>) -> some View {
        if let itemID = ids.first {
            LibraryItemMenu(
                itemID: itemID,
                workspace: workspace,
                includesPrimaryAction: true,
                requestTrash: requestTrash
            )
        } else {
            Button(localizer.t(L.Library.newDownload)) {
                workspace.requestNewDownload()
            }
            Button(localizer.t(L.Library.startAll)) {
                workspace.startAllWaitingTasks()
            }
            .disabled(!workspace.hasWaitingTasks)
        }
    }

    /// Return or a double-click: play the video, or show its files when it
    /// cannot be played. Tasks that are still running are left alone.
    private func open(_ ids: Set<UUID>) {
        guard let itemID = ids.first else { return }
        let files = workspace.fileStatus(for: itemID)
        if files.videoExists {
            workspace.play(itemID: itemID)
        } else if files.revealURL != nil {
            workspace.revealInFinder(itemID: itemID)
        }
    }

    // MARK: Empty states

    @ViewBuilder
    private var emptyState: some View {
        if workspace.isLoaded, workspace.projectedItems.isEmpty {
            if !workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView.search(text: workspace.searchText)
            } else if workspace.accessProblem != nil, workspace.isLibraryEmpty {
                // The detail column explains why and offers what helps.
                ContentUnavailableView(localizer.t(L.Library.cannotOpen), systemImage: "exclamationmark.triangle")
            } else if workspace.unreadableItemCount > 0, workspace.isLibraryEmpty {
                ContentUnavailableView(localizer.t(L.Library.allUnreadable), systemImage: "exclamationmark.triangle")
            } else if workspace.isLibraryEmpty {
                // The detail column owns first run and its paste hint.
                ContentUnavailableView(localizer.t(L.Library.noVideos), systemImage: "tray")
            } else {
                ContentUnavailableView(
                    emptyFilterTitle,
                    systemImage: emptyFilterSymbol,
                    description: Text(localizer.t(L.Library.emptyFilterDetail))
                )
            }
        }
    }

    private var emptyFilterTitle: String {
        switch workspace.sidebarDestination {
        case .all: return localizer.t(L.Library.noVideos)
        case .active: return localizer.t(L.Library.emptyActive)
        case .needsAttention: return localizer.t(L.Library.emptyNeedsAttention)
        case .completed: return localizer.t(L.Library.emptyCompleted)
        case .pinned: return localizer.t(L.Library.emptyPinned)
        case .tag: return localizer.t(L.Library.emptyTag)
        }
    }

    private var emptyFilterSymbol: String {
        switch workspace.sidebarDestination {
        case .all: return "tray"
        case .active: return "arrow.down.circle"
        case .needsAttention: return "checkmark.seal"
        case .completed: return "checkmark.circle"
        case .pinned: return "pin"
        case .tag: return "tag"
        }
    }
}

/// One video in the list: thumbnail, title, a single status line, and a thin
/// progress bar while a task is running.
struct LibraryVideoRow: View {
    let item: MoongateCore.LibraryItem
    let processing: ProcessingSummary?
    let details: LibraryWorkspaceModel.LiveQueueDetails?
    @EnvironmentObject private var localizer: Localizer

    init(
        item: MoongateCore.LibraryItem,
        processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?
    ) {
        self.item = item
        self.processing = processing
        self.details = details
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VideoThumbnail(
                url: item.thumbnail.flatMap { URL(string: $0.urlString) },
                cornerRadius: Radius.control,
                placeholderFont: .caption
            )
            .frame(width: 80, height: 45)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.body)
                    .lineLimit(2)
                LibraryStatusLabel(status: status, text: summary)
                    .font(.caption)
                if let processing, LibraryDisplay.showsProgress(processing) {
                    ProgressView(value: processing.progress)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .tint(details?.isPaused == true ? Color.secondary : Color.accentColor)
                        .accessibilityHidden(true)
                }
            }

            Spacer(minLength: 0)

            if item.isPinned {
                Image(systemName: "pin.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.title)
        .accessibilityValue(accessibilityValue)
    }

    private var status: LibraryStatusLine {
        LibraryDisplay.status(processing, details: details, localizer: localizer)
    }

    private var summary: String {
        LibraryDisplay.rowSummary(item: item, processing: processing, details: details, localizer: localizer)
    }

    private var accessibilityValue: String {
        var parts: [String] = [summary]
        if LibraryDisplay.showsProgress(processing), details?.isPaused != true {
            parts.append(LibraryDisplay.liveDetail(details, localizer: localizer))
        }
        if item.isPinned {
            parts.append(localizer.t(L.Library.alreadyPinned))
        }
        return parts.joined(separator: ", ")
    }
}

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
