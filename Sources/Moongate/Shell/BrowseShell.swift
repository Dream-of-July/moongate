import AppKit
import MoongateCore
import SwiftUI

/// Which main window this build shows. The new one is tried out from a
/// separate build first; after that the old one and this switch go away.
enum MainWindowChoice {
    static let usesBrowseShell =
        Bundle.main.object(forInfoDictionaryKey: "MoongateBrowseShell") as? Bool ?? false
}

/// The main window: the system's glass sidebar and toolbar over a grid of
/// covers, and a full page for one video.
struct BrowseShell: View {
    @ObservedObject var model: ViewModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    @StateObject private var browseHolder: BrowseModel
    @State private var trashItemID: UUID?
    @State private var isDropTargeted = false
    @EnvironmentObject private var localizer: Localizer

    init(model: ViewModel, workspace: LibraryWorkspaceModel, localizer: Localizer) {
        self.model = model
        self.workspace = workspace
        _browseHolder = StateObject(wrappedValue: BrowseModel(workspace: workspace, localizer: localizer))
    }

    var body: some View {
        @Bindable var browse = browseHolder
        NavigationSplitView {
            LibrarySidebar(workspace: workspace)
                .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 280)
        } detail: {
            NavigationStack(path: $browse.path) {
                library(browse)
                    .inspector(isPresented: $workspace.showInspector) { inspectorContent }
                    .navigationDestination(for: PlayerRoute.self) { _ in
                        if let id = browse.playerItemID {
                            PlayerPage(itemID: id, browse: browse, workspace: workspace)
                                .id(id)
                                .toolbar { itemTools }
                                // An inspector outside the stack stays hidden
                                // on a pushed page, so each page has its own.
                                .inspector(isPresented: $workspace.showInspector) { inspectorContent }
                        }
                    }
            }
        }
        .searchable(
            text: $workspace.searchText,
            isPresented: $workspace.searchPresented,
            placement: .toolbar,
            prompt: Text(localizer.t(L.Library.searchVideos))
        )
        .overlay(alignment: .bottom) {
            FeedbackGlass(workspace: workspace, isDropTargeted: isDropTargeted)
        }
        .dropDestination(for: String.self) { items, _ in
            workspace.offerNewDownload(from: items.joined(separator: "\n"))
        } isTargeted: { isDropTargeted = $0 }
        .onChange(of: workspace.sidebarDestination) { browse.path = [] }
        .onChange(of: workspace.searchText) { browse.path = [] }
        .onAppear { forwardNotice(model.enqueueNotice) }
        .onChange(of: model.enqueueNotice) { _, notice in forwardNotice(notice) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            workspace.refreshSelectedFiles()
        }
        .modifier(BrowseDialogs(workspace: workspace, trashItemID: $trashItemID))
    }

    // MARK: Library

    private func library(_ browse: BrowseModel) -> some View {
        content(browse)
            .overlay { emptyState }
            .safeAreaInset(edge: .bottom, spacing: 0) { notices }
            .navigationTitle(LibraryDisplay.filterTitle(workspace.sidebarDestination, localizer: localizer))
            .navigationSubtitle(subtitle(browse))
            .toolbar {
                libraryTools(browse)
                itemTools
            }
    }

    @ViewBuilder
    private func content(_ browse: BrowseModel) -> some View {
        @Bindable var browse = browse
        switch browse.layout {
        case .grid:
            CoverGrid(
                cards: browse.cards,
                selection: $browse.selection,
                minimumWidth: browse.coverMinimumWidth,
                open: { browse.open($0) },
                remove: { removeSelected(browse) },
                paste: pasteLinks,
                fileURL: { browse.fileURL(for: $0) },
                dragURL: { browse.dragFileURL(for: $0) },
                selectTitle: { browse.selectTitle(matching: $0) },
                resizeCovers: { $0 ? browse.enlargeCovers() : browse.shrinkCovers() },
                menu: { NSHostingMenu(rootView: menu(for: $0, browse).environmentObject(localizer)) },
                localizer: localizer,
                accessibilityTitle: localizer.t(L.Library.title)
            )
            // Covers scroll under the glass; the system adds the insets.
            .ignoresSafeArea()
        case .list:
            CoverList(
                browse: browse,
                remove: { removeSelected(browse) },
                paste: pasteLinks,
                menu: { AnyView(menu(for: $0, browse)) }
            )
        }
    }

    private func subtitle(_ browse: BrowseModel) -> String {
        if browse.selection.count > 1 { return localizer.t(L.Library.selectedCount, browse.selection.count) }
        return browse.cards.isEmpty ? "" : localizer.t(L.Library.itemCount, browse.cards.count)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private func libraryTools(_ browse: BrowseModel) -> some ToolbarContent {
        @Bindable var browse = browse
        ToolbarItem {
            Picker(localizer.t(L.Library.showAs), selection: $browse.layout) {
                Label(localizer.t(L.Library.layoutGrid), systemImage: "square.grid.2x2").tag(BrowseLayout.grid)
                Label(localizer.t(L.Library.layoutList), systemImage: "list.bullet").tag(BrowseLayout.list)
            }
            .pickerStyle(.segmented)
            .help(localizer.t(L.Library.showAs))
        }
        ToolbarItem {
            Menu {
                Picker(localizer.t(L.Library.sortBy), selection: $browse.order) {
                    Text(localizer.t(L.Library.sortRecent)).tag(BrowseOrder.recent)
                    Text(localizer.t(L.Library.sortAdded)).tag(BrowseOrder.added)
                    Text(localizer.t(L.Library.sortTitle)).tag(BrowseOrder.title)
                }
                .pickerStyle(.inline)
            } label: {
                Label(localizer.t(L.Library.sortBy), systemImage: "arrow.up.arrow.down")
            }
            .menuIndicator(.hidden)
            .help(localizer.t(L.Library.sortBy))
        }
        ToolbarSpacer(.fixed)
        ToolbarItem {
            ActivityButton(browse: browse, workspace: workspace)
        }
        ToolbarItem {
            Button(localizer.t(L.Library.newDownload), systemImage: "plus") { workspace.requestNewDownload() }
                .buttonStyle(.glassProminent)
                .help(localizer.t(L.Library.newDownloadHelp))
        }
        ToolbarSpacer(.fixed)
    }

    /// About the selected or open video. Disabled instead of removed without
    /// one, so nothing moves when the selection changes.
    @ToolbarContentBuilder
    private var itemTools: some ToolbarContent {
        ToolbarItem {
            if let url = workspace.selectedFiles.revealURL {
                ShareLink(item: url) { shareLabel }
                    .help(localizer.t(L.Library.share))
            } else {
                Button {} label: { shareLabel }
                    .disabled(true)
                    .help(localizer.t(L.Library.share))
            }
        }
        ToolbarItem {
            let title = localizer.t(workspace.showInspector ? L.Library.hideInspector : L.Library.showInspector)
            Button(title, systemImage: "sidebar.trailing") { workspace.toggleInspector() }
                .help(title)
        }
    }

    private var shareLabel: some View {
        Label(localizer.t(L.Library.share), systemImage: "square.and.arrow.up")
    }

    // MARK: Menus and commands

    @ViewBuilder
    private func menu(for ids: Set<UUID>, _ browse: BrowseModel) -> some View {
        if ids.count == 1, let id = ids.first {
            LibraryItemMenu(
                itemID: id, workspace: workspace, includesPrimaryAction: true,
                requestTrash: { trashItemID = $0 },
                perform: { browse.perform($0, on: id) }
            )
        } else if ids.isEmpty {
            Button(localizer.t(L.Library.newDownload)) { workspace.requestNewDownload() }
            Button(localizer.t(L.Library.startAll)) { workspace.startAllWaitingTasks() }
                .disabled(!workspace.hasWaitingTasks)
        } else {
            let urls = ids.compactMap { browse.fileURL(for: $0) }
            let cards = browse.cards.filter { ids.contains($0.id) }
            Button(localizer.t(L.Library.revealInFinder)) {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
            .disabled(urls.isEmpty)
            if cards.contains(where: { !$0.isPinned }) {
                Button(localizer.t(L.Library.pin)) { browse.setPinned(true, on: ids) }
            }
            if cards.contains(where: \.isPinned) {
                Button(localizer.t(L.Library.unpin)) { browse.setPinned(false, on: ids) }
            }
            Divider()
            Button(localizer.t(L.Library.removeFromLibrary)) { browse.removeFromLibrary(ids) }
                .disabled(!ids.contains { workspace.canRemoveFromLibrary(itemID: $0) })
        }
    }

    /// All selected videos leave in one step that one Undo takes back.
    private func removeSelected(_ browse: BrowseModel) {
        if browse.selection.isEmpty { NSSound.beep() } else { browse.removeSelection() }
    }

    private func pasteLinks() {
        guard let links = model.clipboardLinksForNewDownload() else {
            workspace.showToast(localizer.t(L.Library.clipboardHasNoLinks), style: .warning)
            return
        }
        workspace.offerNewDownload(from: links)
    }

    private func forwardNotice(_ notice: String?) {
        guard let notice else { return }
        workspace.showToast(notice)
        model.enqueueNotice = nil
    }

    // MARK: Inspector, notices and empty states

    private var inspectorContent: some View {
        inspectorPage.inspectorColumnWidth(min: 240, ideal: 280, max: 360)
    }

    @ViewBuilder
    private var inspectorPage: some View {
        if let item = workspace.selectedItem {
            LibraryInspector(
                item: item, processing: workspace.selectedProcessing, workspace: workspace,
                requestTrash: { trashItemID = $0 }
            )
            .id(item.id)
        } else {
            Text(localizer.t(L.Library.noSelectedVideo))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var notices: some View {
        LibraryNotices(
            notSavingProblem: workspace.isLibraryEmpty ? nil : workspace.accessProblem,
            updater: workspace.updater,
            checkForUpdates: { workspace.checkForUpdates() },
            retry: { workspace.retryOpeningLibrary() },
            hasDamagedFile: workspace.damagedFileURL != nil,
            unreadableItemCount: workspace.unreadableItemCount,
            restoreFromBackup: { workspace.presentBackups() },
            dismissDamagedFile: { workspace.dismissDamagedFileNotice() }
        )
    }

    /// Exactly one empty state, whatever the reason.
    @ViewBuilder
    private var emptyState: some View {
        if !workspace.isLoaded || !workspace.projectedItems.isEmpty {
            EmptyView()
        } else if !workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView.search(text: workspace.searchText)
        } else if !workspace.isLibraryEmpty {
            ContentUnavailableView(
                LibraryDisplay.emptyFilterTitle(workspace.sidebarDestination, localizer: localizer),
                systemImage: "tray",
                description: Text(localizer.t(L.Library.emptyFilterDetail))
            )
        } else if let problem = workspace.accessProblem {
            LibraryAccessProblemView(
                problem: problem, updater: workspace.updater,
                checkForUpdates: { workspace.checkForUpdates() },
                retry: { workspace.retryOpeningLibrary() },
                showInFinder: { workspace.showLibraryFileInFinder() }
            )
        } else if workspace.unreadableItemCount > 0 {
            LibraryUnreadableItemsView(
                count: workspace.unreadableItemCount, updater: workspace.updater,
                checkForUpdates: { workspace.checkForUpdates() },
                showInFinder: { workspace.showLibraryFileInFinder() }
            )
        } else {
            ContentUnavailableView {
                Label(localizer.t(L.Library.emptyLibraryTitle), systemImage: "arrow.down.circle")
            } description: {
                Text(localizer.t(L.Library.emptyLibraryDetail))
            } actions: {
                Button(localizer.t(L.Library.newDownload)) { workspace.requestNewDownload() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
    }
}

extension LibraryDisplay {
    static func emptyFilterTitle(
        _ destination: LibraryWorkspaceModel.SidebarDestination, localizer: Localizer
    ) -> String {
        switch destination {
        case .all: return localizer.t(L.Library.noVideos)
        case .active: return localizer.t(L.Library.emptyActive)
        case .needsAttention: return localizer.t(L.Library.emptyNeedsAttention)
        case .completed: return localizer.t(L.Library.emptyCompleted)
        case .pinned: return localizer.t(L.Library.emptyPinned)
        case .tag: return localizer.t(L.Library.emptyTag)
        }
    }
}

/// The library's own sheets and the Trash confirmation.
private struct BrowseDialogs: ViewModifier {
    @ObservedObject var workspace: LibraryWorkspaceModel
    @Binding var trashItemID: UUID?
    @EnvironmentObject private var localizer: Localizer

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $workspace.showRecoverySheet) { LibraryRecoverySheet(workspace: workspace) }
            .sheet(isPresented: $workspace.showBackupSheet) {
                LibraryBackupSheet(
                    backups: workspace.backups,
                    restore: { workspace.restore(from: $0) },
                    cancel: { workspace.showBackupSheet = false }
                )
            }
            .sheet(item: $workspace.processingSheet) { sheet in
                if let item = workspace.item(for: sheet.itemID) {
                    ProcessingOptionsSheet(
                        item: item, mode: sheet,
                        configuration: workspace.configuration(for: sheet.itemID),
                        workspace: workspace
                    )
                } else {
                    ContentUnavailableView {
                        Label(localizer.t(L.Library.missingVideoRecord), systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(localizer.t(L.Library.missingVideoRecordDetail))
                    } actions: {
                        Button(localizer.t(L.Common.close)) { workspace.dismissProcessingSheet() }
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(Spacing.xxxl)
                }
            }
            .confirmationDialog(
                localizer.t(L.Library.moveToTrashConfirmation),
                isPresented: Binding(get: { trashItemID != nil }, set: { if !$0 { trashItemID = nil } }),
                titleVisibility: .visible,
                presenting: trashItemID
            ) { id in
                Button(localizer.t(L.Library.moveToTrash), role: .destructive) {
                    workspace.moveArtifactsToTrash(itemID: id)
                }
                Button(localizer.t(L.Common.cancel), role: .cancel) {}
            } message: { _ in
                Text(localizer.t(L.Library.moveToTrashDetail))
            }
    }
}
