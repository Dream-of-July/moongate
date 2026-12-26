import AppKit
import MoongateCore
import MoongateRemoteHost
import SwiftUI
import UniformTypeIdentifiers

/// The main window: the system's glass sidebar and toolbar over a grid of
/// covers, and a full page for one video. Videos play in the player window
/// (`PlayerWindowModel`); this window stays on its page meanwhile.
struct BrowseShell: View {
    @ObservedObject var model: ViewModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    @StateObject private var browseHolder: BrowseModel
    /// The videos whose files wait for the Trash confirmation.
    @State private var trashItemIDs: [UUID] = []
    /// Whether the videos the delete confirmation asks about still have files,
    /// looked at once when it is asked for.
    @State private var trashHasFiles = true
    /// The title of the one video the confirmation asks about.
    @State private var trashItemTitle: String?
    /// Selected videos left out because a task still works on them.
    @State private var trashSkippedCount = 0
    @State private var isDropTargeted = false
    /// Files from Finder are over the window; they are imported, not downloaded.
    @State private var isFileDropTargeted = false
    /// The add popover and its temporary native file picker.
    @State private var addPresentation = AddPresentation()
    /// The home page is on for this window (`HomeSwitch`).
    private let homeEnabled = HomeSwitch.isOn
    /// Notices that arrived while a link was being read.
    @State private var heldNotices: [String] = []
    @State private var showsActivity = false
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var remote: RemoteHostController

    init(model: ViewModel, workspace: LibraryWorkspaceModel, localizer: Localizer) {
        self.model = model
        self.workspace = workspace
        _browseHolder = StateObject(wrappedValue: BrowseModel(workspace: workspace, localizer: localizer))
    }

    /// Links being added, shown as cards before the library's own. The
    /// workspace keeps them, so every page and the phone see the same queue.
    private var adds: AddQueue { workspace.adds }

    var body: some View {
        let browse = browseHolder
        NavigationSplitView {
            LibrarySidebar(workspace: workspace, showsHome: homeEnabled)
                .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 280)
        } detail: {
            NavigationStack(path: Binding(get: { browse.path }, set: { browse.updateNavigationStack($0) })) {
                library(browse)
                    .inspector(isPresented: inspectorIsPresented) { inspectorContent }
                    .navigationDestination(for: BrowseRoute.self) { route in
                        switch route {
                        case .detail:
                            if let id = browse.detailItemID { detailPage(id, browse) }
                        }
                    }
            }
            // Over the content, not the sidebar, so it is centred on what it is
            // about. A video's page has its buttons at the bottom, so there it
            // hangs below the toolbar.
            .overlay(alignment: FeedbackGlass.alignment(on: browse.page)) {
                FeedbackGlass(
                    workspace: workspace,
                    dropHint: DropHint.current(isLinkTargeted: isDropTargeted, isFileTargeted: isFileDropTargeted),
                    offersImportReceipts: true
                )
            }
        }
        // Video files from Finder; links and text go to the drop below.
        .onDrop(of: [.fileURL], isTargeted: $isFileDropTargeted) { providers in
            receiveDroppedFiles(providers)
        }
        .dropDestination(for: String.self) { items, _ in
            let text = items.joined(separator: "\n")
            guard !ViewModel.extractURLs(from: text).isEmpty else {
                // The hint said it could be downloaded; say why nothing happened.
                workspace.showToast(localizer.t(L.Library.dropHasNoLinks), style: .warning)
                return false
            }
            presentAdd(with: text)
            return true
        } isTargeted: { isDropTargeted = $0 }
        .onPasteCommand(of: [.url, .utf8PlainText, .plainText]) { _ in pasteLinks() }
        .modifier(AddRequests(model: model, adds: adds, workspace: workspace, present: presentAdd(with:)))
        .onChange(of: workspace.sidebarDestination) {
            adds.selected.formIntersection(visiblePendingSelection)
            browse.closeBrowsePage()
            clearSelectionOnHome(browse)
        }
        .onChange(of: workspace.searchPresented) { _, open in
            if open { browse.invalidateHomeKeyboardReturn() }
        }
        .onChange(of: workspace.searchText) {
            adds.selected.formIntersection(visiblePendingSelection)
            browse.closeBrowsePage()
            // Clearing a search made from the home page brings the page back.
            clearSelectionOnHome(browse)
        }
        .onAppear {
            adds.didSettle = { addDidSettle($0) }
            forwardNotice(model.enqueueNotice)
            remote.attach(AppRemoteBridge(model: model, workspace: workspace, adds: adds))
            connectPlayerWindow(browse)
        }
        .onChange(of: model.enqueueNotice) { _, notice in forwardNotice(notice) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            workspace.refreshSelectedFiles()
        }
        // Links that were still being added when the app last quit, once the library is
        // there to tell which videos it already has.
        // Only the copy of the app that owns the task records reads them again, so two
        // running copies never add the same link twice.
        .task(id: workspace.isLoaded) {
            guard workspace.isLoaded else { return }
            adds.restorePending(ownsFile: await workspace.jobStore.claimOwnership())
        }
        .modifier(BrowseDialogs(
            workspace: workspace, trashItemIDs: $trashItemIDs, trashHasFiles: trashHasFiles,
            trashItemTitle: trashItemTitle, trashSkippedCount: trashSkippedCount
        ))
        .modifier(BrowseSceneRestoration(browse: browse, workspace: workspace, homeEnabled: homeEnabled))
        .focusedSceneValue(\.browseCommandTarget, BrowseCommandTarget(
            browse: browse, workspace: workspace,
            requestTrash: { requestTrash($0) },
            showActivity: { showsActivity = true },
            importVideos: { chooseVideosToImport() },
            pendingAdd: pendingAddCommands,
            upNext: { upNextRow(for: $0, browse) }
        ))
    }

    // MARK: Player window

    /// The player window opens from here, and reaches back for what this
    /// window owns: the Trash confirmation and the import panel.
    private func connectPlayerWindow(_ browse: BrowseModel) {
        let player = browse.playerWindow
        player.registerSceneOpener { openWindow(id: PlayerWindowScene.id) }
        player.requestTrash = { requestTrash($0) }
        // Once this window is in front, so the panel hangs from it.
        player.importVideos = { DispatchQueue.main.async { chooseVideosToImport() } }
    }

    // MARK: Local videos

    /// File > Import Videos…: the system open panel, then the add popover.
    private func chooseVideosToImport() {
        guard let owner = addPresentation.beginFilePicker() else { return }
        // Let the toolbar popover close before attaching to the main window.
        DispatchQueue.main.async { showImportPicker(ownedBy: owner) }
    }

    private func showImportPicker(ownedBy owner: UUID) {
        guard addPresentation.ownsFilePicker(owner) else { return }
        let panel = NSOpenPanel()
        panel.title = localizer.t(L.Import.panelTitle)
        panel.prompt = localizer.t(L.Import.panelPrompt)
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = LocalVideoImport.openPanelTypes
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            let selection = response == .OK ? panel.urls : nil
            // Restore the draft only after the native sheet gives up focus.
            DispatchQueue.main.async { finishImportPicker(selection, ownedBy: owner) }
        }
        // The main window first: from ＋ the add popover, which held the
        // keyboard, may still be closing and would carry the panel away.
        if let window = NSApp.mainWindow ?? NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private func finishImportPicker(_ selection: [URL]?, ownedBy owner: UUID) {
        let result = addPresentation.finishFilePicker(selection, ownedBy: owner, makeImport: makeImportPopover)
        if let unreadable = result.unreadable {
            workspace.showToast(localizer.t(L.Import.failed, unreadable.lastPathComponent), style: .warning)
        } else {
            workspace.rejectNonVideos(result.rejected)
        }
    }

    private func makeImportPopover(_ videos: [URL]) -> AddPopoverModel {
        AddPopoverModel(files: videos, recognition: workspace.importRecognition, settings: model.settings)
    }

    /// Files dropped: anything that is not a video is turned away
    /// in one line, and the videos wait in the add popover for a choice.
    private func presentImport(_ urls: [URL]) {
        let (videos, rejected) = LocalVideoImport.partition(urls)
        workspace.rejectNonVideos(rejected)
        guard !videos.isEmpty else { return }
        if !addPresentation.offerPopover(makeImportPopover(videos), isFinderDrop: true), rejected.isEmpty {
            workspace.showToast(localizer.t(L.Import.waitsForDraft))
        }
    }

    private func receiveDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        let group = DispatchGroup()
        let collected = DroppedFileURLs()
        for (index, provider) in fileProviders.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { collected.set(url, at: index) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            presentImport(collected.ordered)
        }
        return true
    }

    // MARK: Adding

    private var addCards: [ItemCard] {
        adds.cards(in: workspace.sidebarDestination, searching: workspace.searchText, localizer: localizer)
    }

    private var visiblePendingSelection: Set<UUID> {
        adds.visibleSelection(in: addCards)
    }

    private var addIsPresented: Binding<Bool> {
        let owner = addPresentation.owner
        return Binding(
            get: { addPresentation.owner == owner && addPresentation.isPopoverPresented },
            set: { if !$0 { dismissAddPopover(ownedBy: owner) } }
        )
    }

    private func dismissAddPopover(ownedBy owner: UUID) {
        guard addPresentation.dismissPopover(ownedBy: owner) else { return }
        // Do not present the next popover during the previous one's dismissal.
        DispatchQueue.main.async { addPresentation.offerDeferredPopoverIfIdle() }
    }

    /// The home page selects nothing and its toolbar has no inspector button,
    /// so the inspector stays out of it, search results from it included (the
    /// toolbar stays Home's while one types); it comes back in the library as it was.
    private var inspectorIsPresented: Binding<Bool> {
        Binding(
            get: { workspace.showInspector && !isHome },
            set: { if !isHome { workspace.showInspector = $0 } }
        )
    }

    @ViewBuilder
    private func addContent() -> some View {
        if let addPopover = addPresentation.popover {
            let owner = addPresentation.owner
            AddPopover(
                popover: addPopover, adds: adds, model: model,
                importFiles: { files, configuration in
                    workspace.importVideos(files, configuration: configuration)
                },
                chooseFiles: chooseVideosToImport,
                addOnline: { links in try await workspace.addStreamLinks(links) },
                receiveLinks: presentAdd(with:)
            ) { dismissAddPopover(ownedBy: owner) }
                .environmentObject(localizer)
        }
    }

    /// Every way to add ends here: ＋, ⌘N, ⌘V, dragging links in, and the
    /// library's own "download again". Links come from `text`, or else from
    /// the clipboard. An open popover takes the new links instead.
    private func presentAdd(with text: String?) {
        if let addPopover = addPresentation.popover, !addPresentation.isChoosingFiles,
           !addPopover.isImportingFiles {
            // ⌘N again while it is open: new links on the clipboard join it.
            if let text = text ?? model.clipboardLinksForNewDownload() { addPopover.append(text) }
            return
        }
        let links = ViewModel.extractURLs(from: text ?? model.clipboardLinksForNewDownload() ?? "")
        addPresentation.offerPopover(AddPopoverModel(links: links, settings: model.settings))
    }

    /// The Video menu's commands for the one link card selected, the same as
    /// its context menu.
    private var pendingAddCommands: PendingAddCommands? {
        let selected = visiblePendingSelection
        guard browseHolder.selection.isEmpty, selected.count == 1, let id = selected.first,
              let entry = adds.entry(id) else { return nil }
        var retry: (() -> Void)?
        if case .failed(let issue) = entry.state, PendingAddFix.canRetry(issue) {
            retry = { adds.retry(id) }
        }
        return PendingAddCommands(
            retry: retry,
            remove: {
                guard visiblePendingSelection.contains(id) else { return }
                adds.remove(id)
            },
            copyLink: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.link, forType: .string)
            }
        )
    }

    private func openPendingAdd(_ entry: AddQueue.Entry) {
        guard case .failed(let issue) = entry.state else { return }
        PendingAddFix.perform(issue, entryID: entry.id, adds: adds, model: model)
    }

    // MARK: Library

    private func library(_ browse: BrowseModel) -> some View {
        content(browse)
            .overlay { emptyState }
            .safeAreaBar(edge: .bottom) { notices }
            .navigationTitle(LibraryDisplay.filterTitle(workspace.sidebarDestination, localizer: localizer))
            .navigationSubtitle(showsHome ? "" : subtitle(browse))
            .toolbar {
                if isHome {
                    homeTools(browse)
                } else {
                    libraryTools(browse)
                    ToolbarSpacer(.fixed)
                    itemTools(on: .library)
                }
            }
            // On the library page only: it filters the library, and a video's
            // page searches its own transcript instead.
            .searchable(
                text: $workspace.searchText,
                isPresented: $workspace.searchPresented,
                placement: .toolbar,
                prompt: Text(localizer.t(L.Library.searchVideos))
            )
    }

    /// The home page is chosen in the sidebar. Its toolbar stays while a search
    /// shows results, so nothing jumps under the pointer as one types.
    private var isHome: Bool { homeEnabled && workspace.sidebarDestination == .home }

    /// The home page selects nothing, so no command acts on a video or a link
    /// that is no longer on screen.
    private func clearSelectionOnHome(_ browse: BrowseModel) {
        guard showsHome else { return }
        browse.selection = []
        adds.selected = []
    }

    /// The card with the home page's keyboard is its selection, so the Video
    /// menu and ⌘↓ act on what the ring shows; nothing once the page loses the
    /// keyboard. A video's page opening over it keeps the video it opened.
    private func selectOnHome(_ id: UUID?, _ browse: BrowseModel) {
        guard showsHome, browse.path.isEmpty else { return }
        if let id, adds.contains(id) {
            browse.selection = []
            adds.selected = [id]
        } else {
            adds.selected = []
            browse.selection = id.map { [$0] } ?? []
        }
    }

    /// Searching from the home page shows the results as the grid.
    private var showsHome: Bool {
        isHome && workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The row a video is chosen in on the home page, for the player's Up
    /// Next, as the card's own buttons use. Nil elsewhere, and on a page over
    /// the home page: the library's order, or the row that page came from.
    private func upNextRow(for id: UUID, _ browse: BrowseModel) -> [UUID]? {
        guard showsHome, browse.path.isEmpty else { return nil }
        return homeLayout(browse).upNextOrder(containing: id)
    }

    private func homeLayout(_ browse: BrowseModel) -> HomeLayout {
        let links = adds.entries.filter { $0.failure == nil }
        return HomeShelves.build(
            cards: browse.cards,
            working: browse.workingIDs,
            attention: browse.attentionIDs,
            tags: Dictionary(workspace.envelope.items.map { ($0.id, $0.tags) }, uniquingKeysWith: { first, _ in first }),
            links: links.map { AddQueue.card(for: $0, localizer: localizer, componentActivity: adds.components?.activity) },
            failedLinks: adds.entries.count - links.count
        )
    }

    /// Reproject the current Home when detail actually returns. A late SwiftUI
    /// render from an old shelf is not the collection the keyboard sees now.
    private func takeHomeKeyboardReturn(
        _ receiptID: UUID, rendered: HomeFocusTarget?, shownHero: UUID?, browse: BrowseModel
    ) -> HomeFocusTarget? {
        let currentHome: HomeFocusMap?
        if showsHome, browse.path.isEmpty, !workspace.searchPresented {
            // Grid column count affects placement, never membership of the exact target.
            currentHome = HomeFocusMap(layout: homeLayout(browse), heroID: shownHero, gridColumns: 1)
        } else {
            currentHome = nil
        }
        return browse.takeHomeKeyboardReturn(id: receiptID, renderedTarget: rendered, currentHome: currentHome)
    }

    private func openFromHomeKeyboard(_ target: HomeFocusTarget, layout: HomeLayout, browse: BrowseModel) {
        guard showsHome, browse.path.isEmpty, !workspace.searchPresented else { return }
        browse.invalidateHomeKeyboardReturn()
        let id = target.id
        let row = layout.upNextOrder(containing: id)
        if target.section == .hero {
            // Keep the public hero's direct player route, without a detail Back receipt.
            browse.open(id, upNext: row)
        } else if let entry = adds.entry(id) {
            openPendingAdd(entry)
        } else {
            browse.activate(id, upNext: row, keyboardHomeTarget: target)
        }
    }

    @ViewBuilder
    private func content(_ browse: BrowseModel) -> some View {
        @Bindable var browse = browse
        if showsHome {
            let layout = homeLayout(browse)
            HomeView(
                layout: layout,
                // A click on a card plays a video that plays here, as the grid
                // does (D1); anything else opens the video's page, as 查看详情
                // does. Up Next follows the row.
                open: { id in
                    browse.invalidateHomeKeyboardReturn()
                    if let entry = adds.entry(id) {
                        openPendingAdd(entry)
                    } else {
                        browse.activate(id, upNext: layout.upNextOrder(containing: id))
                    }
                },
                play: { id in
                    browse.invalidateHomeKeyboardReturn()
                    browse.open(id, upNext: layout.upNextOrder(containing: id))
                },
                playFromBeginning: { id in
                    browse.invalidateHomeKeyboardReturn()
                    browse.open(id, fromBeginning: true, upNext: layout.upNextOrder(containing: id))
                },
                showDetail: { browse.showDetail($0, upNext: layout.upNextOrder(containing: $0)) },
                menu: { AnyView(menu(for: [$0], browse)) },
                subtitles: { workspace.item(for: $0).flatMap { DetailWording.subtitles($0, localizer: localizer) } },
                showDestination: { destination in
                    browse.invalidateHomeKeyboardReturn()
                    workspace.sidebarDestination = destination
                },
                keyboardOpen: { openFromHomeKeyboard($0, layout: layout, browse: browse) },
                keyboardReturn: browse.readyHomeKeyboardReturn,
                takeKeyboardReturn: { receiptID, rendered, shownHero in
                    takeHomeKeyboardReturn(receiptID, rendered: rendered, shownHero: shownHero, browse: browse)
                },
                focusChanged: { selectOnHome($0, browse) }
            )
        } else {
            libraryContent(browse)
        }
    }

    @ViewBuilder
    private func libraryContent(_ browse: BrowseModel) -> some View {
        @Bindable var browse = browse
        switch browse.layout {
        case .grid:
            CoverGrid(
                cards: browse.cards(adding: addCards),
                // Links being added are not videos yet, so they are not selected.
                selection: Binding(
                    get: { browse.selection.union(adds.selected) },
                    set: { ids in
                        adds.selected = ids.filter(adds.contains)
                        browse.selection = ids.filter { !adds.contains($0) }
                    }
                ),
                minimumWidth: browse.coverMinimumWidth,
                open: { id in
                    if let entry = adds.entry(id) { openPendingAdd(entry) } else { browse.activate(id) }
                },
                matches: workspace.subtitleMatches,
                openMatch: { browse.openSubtitleMatch($0) },
                remove: { trashSelected(browse) },
                paste: pasteLinks,
                fileURL: { adds.contains($0) ? nil : browse.fileURL(for: $0) },
                dragURL: { adds.contains($0) ? nil : browse.dragFileURL(for: $0) },
                selectTitle: { browse.selectTitle(matching: $0) },
                resizeCovers: { $0 ? browse.enlargeCovers() : browse.shrinkCovers() },
                menu: { NSHostingMenu(rootView: menu(for: $0, browse).environmentObject(localizer)) },
                localizer: localizer,
                accessibilityTitle: localizer.t(L.Library.title),
                quickLook: browse.quickLook
            )
            // Covers scroll under the glass; the system adds the insets.
            .ignoresSafeArea()
        case .list:
            CoverList(
                browse: browse,
                remove: { trashSelected(browse) },
                paste: pasteLinks,
                menu: { AnyView(menu(for: $0, browse)) },
                pending: addCards,
                pendingSelection: Binding(get: { adds.selected }, set: { adds.selected = $0 }),
                openPending: { id in
                    guard let entry = adds.entry(id) else { return false }
                    openPendingAdd(entry)
                    return true
                },
                matches: workspace.subtitleMatches
            )
        }
    }

    private func subtitle(_ browse: BrowseModel) -> String {
        let resultCount = workspace.projectedItems.count
        if resultCount == 0, workspace.subtitleSearchStatus != .complete { return "" }
        return LibrarySubtitleWording.subtitle(
            selectionCount: browse.selection.count,
            isSearching: !workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            resultCount: resultCount,
            localizer: localizer
        )
    }

    // MARK: Toolbar

    /// The library's own tools, after the title: how the library is shown,
    /// then its tasks. Plain symbols, as HIG Toolbars asks; tint is for a
    /// confirming action such as Done, which this page does not have.
    @ToolbarContentBuilder
    private func libraryTools(_ browse: BrowseModel) -> some ToolbarContent {
        @Bindable var browse = browse
        ToolbarItemGroup {
            Picker(localizer.t(L.Library.showAs), selection: $browse.layout) {
                Label(localizer.t(L.Library.layoutGrid), systemImage: "square.grid.2x2").tag(BrowseLayout.grid)
                Label(localizer.t(L.Library.layoutList), systemImage: "list.bullet").tag(BrowseLayout.list)
            }
            .pickerStyle(.segmented)
            .help(localizer.t(L.Library.showAs))
            Menu {
                Picker(localizer.t(L.Library.sortBy), selection: $browse.order) {
                    Text(localizer.t(L.Library.sortRecent)).tag(BrowseOrder.recent)
                    Text(localizer.t(L.Library.sortAdded)).tag(BrowseOrder.added)
                    Text(localizer.t(L.Library.sortTitle)).tag(BrowseOrder.title)
                }
                .pickerStyle(.inline)
                // As in Finder's View > Sort By: the direction below the orders.
                Divider()
                Toggle(localizer.t(L.Library.sortAscending), isOn: Binding(
                    get: { browse.orderIsAscending }, set: { if $0 { browse.orderIsAscending = true } }
                ))
                Toggle(localizer.t(L.Library.sortDescending), isOn: Binding(
                    get: { !browse.orderIsAscending }, set: { if $0 { browse.orderIsAscending = false } }
                ))
            } label: {
                Label(localizer.t(L.Library.sortBy), systemImage: "arrow.up.arrow.down")
            }
            .menuIndicator(.hidden)
            .help(localizer.t(L.Library.sortBy))
        }
        ToolbarSpacer(.fixed)
        taskTools(browse)
    }

    /// The home page has no selection, so no Share or inspector: the iPhone
    /// button on its own, then the tasks and ＋, and the search field (D9).
    /// Pairing lives on the home page only, so the library's and a video's
    /// toolbars stay as they are. Without a title (the picture says where
    /// you are) the toolbar keeps these at the leading end: a flexible
    /// spacer only stops the pair midway, since the search field keeps a
    /// stretch of its own.
    @ToolbarContentBuilder
    private func homeTools(_ browse: BrowseModel) -> some ToolbarContent {
        // Beside the sidebar button, apart from the rest: it pairs a phone,
        // it does not act on the library.
        ToolbarItem(placement: .navigation) { RemotePhoneButton() }
        taskTools(browse)
        ToolbarSpacer(.fixed)
        DefaultToolbarItem(kind: .search, placement: .automatic)
    }

    /// The task ring and ＋, the same on the library page and the home page.
    @ToolbarContentBuilder
    private func taskTools(_ browse: BrowseModel) -> some ToolbarContent {
        ToolbarItemGroup {
            ActivityButton(browse: browse, workspace: workspace, adds: adds, model: model, isPresented: $showsActivity)
            Button(localizer.t(L.Library.newDownload), systemImage: "plus") { presentAdd(with: nil) }
                .help(localizer.t(L.Library.newDownload))
                .popover(isPresented: addIsPresented, arrowEdge: .bottom) { addContent() }
        }
    }

    /// About the selected or open video, on both pages: Share, then the
    /// library's search field on the library page, and last the inspector's
    /// toggle, the trailing counterpart of the sidebar's. Share is disabled
    /// instead of removed without a video, so nothing moves when the
    /// selection changes. Export is not here: its symbol reads as Share's
    /// twin, and File > Export, the context menu and the inspector have it.
    @ToolbarContentBuilder
    private func itemTools(on page: BrowsePage) -> some ToolbarContent {
        ToolbarItemGroup {
            if let url = workspace.selectedFiles.revealURL {
                ShareLink(item: url) { shareLabel }
                    .help(localizer.t(L.Library.share))
            } else {
                Button {} label: { shareLabel }
                    .disabled(true)
                    .help(localizer.t(L.Library.share))
            }
        }
        ToolbarSpacer(.fixed)
        if page == .library {
            DefaultToolbarItem(kind: .search, placement: .automatic)
            ToolbarSpacer(.fixed)
        }
        ToolbarItem {
            let toggle = page.inspectorToggle(isShown: workspace.showInspector)
            Button(localizer.t(toggle.titleKey), systemImage: toggle.systemImage) { workspace.toggleInspector() }
                .help(localizer.t(toggle.titleKey))
        }
    }

    /// A video's own page: its tasks and ＋, Share, then Show Info (D9). No
    /// search: it has nothing to search, and typing would send it back.
    /// Export is in its "…".
    private func detailPage(_ id: UUID, _ browse: BrowseModel) -> some View {
        DetailPage(
            itemID: id, browse: browse, workspace: workspace, positions: browse.playbackPositions,
            run: { browse.run($0, confirmTrash: { requestTrash($0) }) }
        )
        .toolbar {
            taskTools(browse)
            ToolbarSpacer(.fixed)
            itemTools(on: .detail)
        }
        .toolbar(removing: .search)
        // An inspector outside the stack stays hidden on a pushed page.
        .inspector(isPresented: $workspace.showInspector) { inspectorContent }
        .id(id)
    }

    private var shareLabel: some View {
        Label(localizer.t(L.Library.share), systemImage: "square.and.arrow.up")
    }

    // MARK: Menus and commands

    /// A link still being added has its own menu; the background offers
    /// adding; videos get what applies to them, for one or several at once:
    /// one video also its own page (查看详情), since a click plays it (D1).
    @ViewBuilder
    private func menu(for ids: Set<UUID>, _ browse: BrowseModel) -> some View {
        if ids.count == 1, let id = ids.first, let entry = adds.entry(id) {
            PendingAddMenu(entry: entry, adds: adds, model: model)
        } else if ids.isEmpty {
            Button(localizer.t(L.App.newDownloadMenu)) { workspace.requestNewDownload() }
            // Only when there is something to start: a context menu offers what can be done now.
            if workspace.hasWaitingTasks {
                Button(localizer.t(L.Library.startAll)) { workspace.startAllWaitingTasks() }
            }
        } else {
            if ids.count == 1, !showsHome, let id = ids.first, let match = workspace.subtitleMatches[id] {
                Button(match.accessibilityLabel(localizer: localizer)) { browse.openSubtitleMatch(match) }
                    .keyboardShortcut(.return, modifiers: .option)
                Divider()
            }
            BrowseItemMenu(
                actions: browse.itemActions(for: ids),
                componentsOutdated: { workspace.componentsAreOutdated(for: $0) },
                shareURL: { browse.fileURL(for: $0) }
            ) { entry in
                browse.run(entry, confirmTrash: { requestTrash($0) }, upNext: { upNextRow(for: $0, browse) })
            }
        }
    }

    /// Opens the delete confirmation for these videos.
    private func requestTrash(_ ids: [UUID]) {
        let ids = workspace.trashRequest(ids)
        trashHasFiles = workspace.trashRequestHasFiles(ids)
        trashItemTitle = ids.count == 1 ? ids.first.flatMap { workspace.item(for: $0)?.title } : nil
        // Asked about the selection: say which of it stays because a task still runs.
        let selection = browseHolder.selection
        trashSkippedCount = Set(ids).isSubset(of: selection)
            ? selection.subtracting(ids).filter { workspace.item(for: $0) != nil && !workspace.canMoveToTrash(itemID: $0) }.count
            : 0
        trashItemIDs = ids
    }

    /// Delete: the selected videos are deleted after the Trash confirmation.
    /// Selected links that are still being added are simply dropped.
    private func trashSelected(_ browse: BrowseModel) {
        let pending = visiblePendingSelection
        pending.forEach(adds.remove)
        if !browse.selection.isEmpty {
            browse.trashSelection { requestTrash($0) }
        } else if pending.isEmpty {
            NSSound.beep()
        }
    }

    private func pasteLinks() {
        guard let links = model.clipboardLinksForNewDownload() else {
            workspace.showToast(localizer.t(L.Library.clipboardHasNoLinks), style: .warning)
            return
        }
        presentAdd(with: links)
    }

    private func forwardNotice(_ notice: String?) {
        guard let notice else { return }
        model.enqueueNotice = nil
        // While a link is read its summary may arrive here first. Hold every
        // notice until the read settles, then show all but that summary.
        guard !adds.isReading else {
            heldNotices.append(notice)
            return
        }
        workspace.showToast(notice)
    }

    /// The card shows a failed link, and the new item shows a started one.
    /// What neither can show is said once here: notices held during the read,
    /// and warnings such as translation not being ready for this video.
    private func addDidSettle(_ result: NewDownloadResult) {
        let notice = AddQueue.notice(after: result, held: heldNotices)
        heldNotices = []
        if let notice { workspace.showToast(notice.text, style: notice.isWarning ? .warning : .info) }
    }

    // MARK: Inspector, notices and empty states

    private var inspectorContent: some View {
        inspectorPage.inspectorColumnWidth(
            min: Layout.inspectorMinWidth, ideal: Layout.inspectorIdealWidth, max: Layout.inspectorMaxWidth
        )
    }

    @ViewBuilder
    private var inspectorPage: some View {
        let browse = browseHolder
        // Several videos chosen in the grid: say so instead of "No Selection".
        // A video's page is always about its one video.
        if browse.path.isEmpty, browse.selection.count > 1 {
            ContentUnavailableView(
                localizer.t(L.Library.inspectorSelectedVideos, browse.selection.count),
                systemImage: "square.stack"
            )
        } else if let item = workspace.selectedItem {
            LibraryInspector(
                item: item, processing: workspace.selectedProcessing, workspace: workspace,
                perform: { browse.perform($0, on: item.id) }
            )
            .id(item.id)
        } else {
            Text(localizer.t(L.Library.noSelectedVideo))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var notices: some View {
        VStack(spacing: 0) {
            LibraryNotices(
                notSavingProblem: workspace.isLibraryEmpty ? nil : workspace.accessProblem,
                updater: workspace.updater,
                checkForUpdates: { workspace.checkForUpdates() },
                retry: { workspace.retryOpeningLibrary() },
                hasDamagedFile: workspace.damagedFileURL != nil,
                // When nothing can be read the empty state already says so.
                unreadableItemCount: emptyStateKind == .unreadable(count: workspace.unreadableItemCount)
                    ? 0 : workspace.unreadableItemCount,
                restoreFromBackup: { workspace.presentBackups() },
                dismissDamagedFile: { workspace.dismissDamagedFileNotice() }
            )
            if BrowseEmptyState.showsIncompleteSearchNotice(hasCards: hasLibraryCards, status: workspace.subtitleSearchStatus) {
                HStack(spacing: Spacing.md) {
                    Text(localizer.t(L.Library.subtitleSearchIncomplete))
                    Spacer(minLength: 0)
                    retrySubtitleSearchButton.controlSize(.small)
                }
                .padding(Spacing.lg)
            }
        }
    }

    private var hasLibraryCards: Bool { !workspace.projectedItems.isEmpty || !addCards.isEmpty }

    private var retrySubtitleSearchButton: some View {
        Button(localizer.t(L.Library.retrySubtitleSearch)) { workspace.retrySubtitleSearch() }
            .accessibilityIdentifier("library.search.retry")
    }

    private var emptyStateKind: BrowseEmptyState? {
        BrowseEmptyState.decide(
            isLoaded: workspace.isLoaded,
            hasCards: hasLibraryCards,
            searchText: workspace.searchText,
            destination: workspace.sidebarDestination,
            isLibraryEmpty: workspace.isLibraryEmpty,
            accessProblem: workspace.accessProblem,
            unreadableItemCount: workspace.unreadableItemCount,
            subtitleSearchStatus: workspace.subtitleSearchStatus
        )
    }

    /// Exactly one empty state, whatever the reason; `BrowseEmptyState`
    /// decides which.
    @ViewBuilder
    private var emptyState: some View {
        switch emptyStateKind {
        case nil:
            // Reading a large library: nothing for half a second, then a plain spinner,
            // so a slow read does not look like an empty library.
            if !workspace.isLoaded {
                DelayedProgressView(delay: DelayedProgressView.library)
            }
        case .searching(let query):
            SubtitleSearchWaiting(
                searching: localizer.t(L.Library.searchingSubtitles),
                delayed: localizer.t(L.Library.subtitleSearchDelayed)
            )
            .id(query)
            .allowsHitTesting(false)
        case .incompleteSearch:
            ContentUnavailableView {
                Label(localizer.t(L.Library.subtitleSearchIncomplete), systemImage: "magnifyingglass")
            } actions: {
                retrySubtitleSearchButton
            }
        case .search(let text):
            if BrowseEmptyState.offersSearchInAll(destination: workspace.sidebarDestination) {
                // Searching one filter finds nothing: say so, and offer the whole
                // library, or it reads as if no video had it.
                ContentUnavailableView {
                    Label(localizer.t(L.Library.noSearchResults, text), systemImage: "magnifyingglass")
                } actions: {
                    Button(localizer.t(L.Library.searchAllVideos)) { workspace.sidebarDestination = .all }
                }
            } else {
                ContentUnavailableView.search(text: text)
            }
        case .filter(let destination):
            ContentUnavailableView {
                Label(
                    LibraryDisplay.emptyFilterTitle(destination, localizer: localizer),
                    systemImage: LibraryDisplay.emptyFilterSymbol(destination)
                )
            } actions: {
                if emptyStateKind?.offersShowAll == true {
                    Button(localizer.t(L.Library.showAllVideos)) { workspace.sidebarDestination = .all }
                }
            }
        case .cannotOpen(let problem):
            LibraryAccessProblemView(
                problem: problem, updater: workspace.updater,
                checkForUpdates: { workspace.checkForUpdates() },
                retry: { workspace.retryOpeningLibrary() },
                showInFinder: { workspace.showLibraryFileInFinder() }
            )
        case .unreadable(let count):
            LibraryUnreadableItemsView(
                count: count, updater: workspace.updater,
                checkForUpdates: { workspace.checkForUpdates() },
                showInFinder: { workspace.showLibraryFileInFinder() }
            )
        case .emptyLibrary:
            // Not blue: the prominent style is kept for confirming a sheet.
            ContentUnavailableView {
                Label(localizer.t(L.Library.emptyLibraryTitle), systemImage: "tray")
            } description: {
                Text(localizer.t(L.Library.emptyLibraryDetail))
            } actions: {
                // A link, or a video already on this Mac.
                HStack(spacing: Spacing.md) {
                    Button(localizer.t(L.App.newDownloadMenu)) { workspace.requestNewDownload() }
                    Button(localizer.t(L.Import.menuItem)) { chooseVideosToImport() }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }
}

/// A slow file read can stay in flight. Keep typing usable and replace the
/// spinner with an honest status instead of pretending the search finished.
private struct SubtitleSearchWaiting: View {
    let searching: String
    let delayed: String
    @State private var isDelayed = false

    var body: some View {
        Group {
            if isDelayed {
                Text(delayed)
            } else {
                ProgressView(searching)
            }
        }
        .task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            isDelayed = true
        }
    }
}

extension LibraryDisplay {
    static func emptyFilterTitle(
        _ destination: LibraryWorkspaceModel.SidebarDestination, localizer: Localizer
    ) -> String {
        switch destination {
        case .home, .all: return localizer.t(L.Library.noVideos)
        case .active: return localizer.t(L.Library.emptyActive)
        case .needsAttention: return localizer.t(L.Library.emptyNeedsAttention)
        case .completed: return localizer.t(L.Library.emptyCompleted)
        case .pinned: return localizer.t(L.Library.emptyPinned)
        case .tag: return localizer.t(L.Library.emptyTag)
        }
    }

    static func emptyFilterSymbol(_ destination: LibraryWorkspaceModel.SidebarDestination) -> String {
        switch destination {
        case .home, .all: return "tray"
        case .active: return "arrow.down.circle"
        case .needsAttention: return "checkmark.seal"
        case .completed: return "checkmark.circle"
        case .pinned: return "pin"
        case .tag: return "tag"
        }
    }
}

/// The library's own sheets and the Trash confirmation.
private struct BrowseDialogs: ViewModifier {
    @ObservedObject var workspace: LibraryWorkspaceModel
    @Binding var trashItemIDs: [UUID]
    let trashHasFiles: Bool
    var trashItemTitle: String?
    var trashSkippedCount = 0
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
                    } actions: {
                        Button(localizer.t(L.Common.close)) { workspace.dismissProcessingSheet() }
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(Spacing.xxxl)
                }
            }
            .confirmationDialog(
                TrashConfirmationWording.title(
                    count: trashItemIDs.count, hasFiles: trashHasFiles, name: trashItemTitle, localizer: localizer
                ),
                isPresented: Binding(get: { !trashItemIDs.isEmpty }, set: { if !$0 { trashItemIDs = [] } }),
                titleVisibility: .visible,
                presenting: trashItemIDs
            ) { ids in
                // Only the videos the dialog was opened for, never the selection.
                Button(localizer.t(TrashConfirmationWording.buttonKey(hasFiles: trashHasFiles)), role: .destructive) {
                    workspace.moveArtifactsToTrash(itemIDs: ids)
                }
                Button(localizer.t(L.Common.cancel), role: .cancel) {}
            } message: { ids in
                Text(TrashConfirmationWording.detail(
                    several: ids.count > 1, hasFiles: trashHasFiles, skipped: trashSkippedCount, localizer: localizer
                ))
            }
    }
}

/// The wording of the delete confirmation. Videos with files are asked about
/// as Move to Trash; videos without any only lose their records, and the
/// dialog says that instead.
enum TrashConfirmationWording {
    /// Longer titles are cut in the middle of the dialog's title line otherwise.
    static let nameLimit = 40

    /// One video with files is named, so it is clear which one goes.
    @MainActor
    static func title(count: Int, hasFiles: Bool, name: String? = nil, localizer: Localizer) -> String {
        switch (count > 1, hasFiles) {
        case (true, true): return localizer.t(L.Library.moveSeveralToTrashConfirmation, count)
        case (false, true):
            guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                return localizer.t(L.Library.moveToTrashConfirmation)
            }
            let shown = name.count > nameLimit ? String(name.prefix(nameLimit - 1)) + "…" : name
            return localizer.t(L.Library.moveNamedToTrashConfirmation, shown)
        case (true, false): return localizer.t(L.Library.deleteSeveralRecordsConfirmation, count)
        case (false, false): return localizer.t(L.Library.deleteRecordConfirmation)
        }
    }

    static func detailKey(several: Bool, hasFiles: Bool) -> String {
        switch (several, hasFiles) {
        case (true, true): return L.Library.moveSeveralToTrashDetail
        case (false, true): return L.Library.moveToTrashDetail
        case (true, false): return L.Library.deleteSeveralRecordsDetail
        case (false, false): return L.Library.deleteRecordDetail
        }
    }

    /// The detail, and how many selected videos stay because a task still runs.
    @MainActor
    static func detail(several: Bool, hasFiles: Bool, skipped: Int, localizer: Localizer) -> String {
        let detail = localizer.t(detailKey(several: several, hasFiles: hasFiles))
        guard skipped > 0 else { return detail }
        return detail + "\n" + localizer.t(L.Library.trashSkipsRunning, skipped)
    }

    static func buttonKey(hasFiles: Bool) -> String {
        hasFiles ? L.Library.moveToTrash : L.Library.deleteRecord
    }
}
