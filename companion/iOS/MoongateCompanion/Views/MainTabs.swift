import MoongateRemoteCore
import SwiftUI

struct MainTabs: View {
    @Environment(AppModel.self) private var model
    @State private var tab = 0
    @State private var query = ""

    var body: some View {
        TabView(selection: $tab) {
            Tab("首页", systemImage: "house", value: 0) {
                BrowseStack { HomeView() }
            }
            Tab("资料库", systemImage: "square.grid.2x2", value: 1) {
                BrowseStack { LibraryView() }
            }
            Tab(value: 2, role: .search) {
                BrowseStack {
                    SearchView(query: query)
                        // Only on this tab, and always shown: the tab exists
                        // to type, so the field is there the moment it opens.
                        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索视频")
                }
            }
        }
        // While a video is docked, keep both rows stable. Rapid reversals
        // otherwise animate the accessory through the tab bar on expansion.
        .tabBarMinimizeBehavior(PlayerPresenter.shared.inBar != nil ||
            PlayerPresenter.shared.coversPage || PageTop.shared.isOpeningBar ? .never : .onScrollDown)
        .nowPlayingAccessory()
        .safeAreaInset(edge: .top, spacing: 0) {
            if let notice = model.externalFirstPairingFeedback.homeNotice {
                ExternalFirstPairingNotice(notice: notice)
                    .id(notice.id)
                    .padding(.horizontal, Theme.margin)
                    .padding(.bottom, 8)
            }
        }
        .onChange(of: model.openedLibrary) { tab = 1 }
    }
}

/// A page has scrolled back to its top: for a moment the tab bar may not
/// stay minimised, which opens it out. Only a moment: held while the page
/// sat at the top, the next scroll down began under that rule and the bar
/// never minimised for it.
@MainActor
@Observable
final class PageTop {
    static let shared = PageTop()
    private(set) var isOpeningBar = false
    @ObservationIgnored private var task: Task<Void, Never>?

    func reachedTop() {
        task?.cancel()
        isOpeningBar = true
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.isOpeningBar = false
        }
    }
}

extension View {
    /// Tells the tab bar when this page's scroll is back at its top.
    func reportsPageTop() -> some View {
        onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentOffset.y + geo.contentInsets.top <= 1
        } action: { _, atTop in
            if atTop { PageTop.shared.reachedTop() }
        }
    }
}

/// One tab's navigation. Tapping a video plays it or opens its info as a
/// sheet, so the only page a tab pushes is a shelf's full list: browse,
/// then play, two levels at most.
private struct BrowseStack<Root: View>: View {
    @Environment(AppModel.self) private var model
    @Namespace private var namespace
    @State private var path = NavigationPath()
    @State private var opener = ItemOpener()
    @ViewBuilder var root: Root

    var body: some View {
        NavigationStack(path: $path) {
            root
                .navigationDestination(for: ShelfKind.self) { kind in
                    ShelfPage(kind: kind)
                }
        }
        // On the stack, not the root, so the full lists get them too.
        .environment(\.itemZoomNamespace, namespace)
        .environment(opener)
        .onChange(of: model.openedLibrary) { path = NavigationPath() }
        .sheet(item: $opener.info) { target in
            infoSheet(target)
        }
        .itemActionSheet($opener.action)
        .alert("重命名", isPresented: Binding(get: { opener.renaming != nil }, set: { if !$0 { opener.renaming = nil } }),
               presenting: opener.renaming) { item in
            TextField("视频标题", text: $opener.editedTitle)
            Button("取消", role: .cancel) {}
            Button("保存") {
                do { try model.streams.rename(item.id, title: opener.editedTitle) }
                catch { opener.problem = "未能更改标题，请检查储存空间" }
            }
            .disabled(opener.editedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        // An alert cannot come from under a sheet; the info sheet has its own.
        .modifier(ProblemAlert(opener: opener, active: opener.info == nil && opener.action == nil))
    }

    /// The info sheet grows out of the card it was opened from.
    @ViewBuilder
    private func infoSheet(_ target: InfoTarget) -> some View {
        let sheet = ItemInfoSheet(itemID: target.itemID)
            .environment(opener)
            .environment(\.itemZoomNamespace, namespace)
            .modifier(ProblemAlert(opener: opener, active: true))
        if let source = target.sourceID {
            sheet.navigationTransition(.zoom(sourceID: source, in: namespace))
        } else {
            sheet
        }
    }
}

/// Why the video just tapped did not start. An alert can only come from the
/// screen on top, so the tab and its info sheet each carry one and only one
/// of them is active.
private struct ProblemAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    let opener: ItemOpener
    let active: Bool

    func body(content: Content) -> some View {
        content.alert(opener.problem ?? "", isPresented: Binding(
            get: { active && opener.problem != nil },
            set: { if !$0 { opener.problem = nil } }
        )) {
            if case .offline = model.link, model.canRetry {
                Button("重试") { model.connect() }
            }
            Button("好", role: .cancel) {}
        }
    }
}

// MARK: - Shared chrome

private extension View {
    /// The toolbar and sheets 首页 and 资料库 share: add a video and the
    /// Mac's state as one group, and the offline line. `lead` is an extra
    /// button in its own group before them. `offlineNotice` false where a
    /// picture runs under the bars: the page says it under its Play button
    /// instead of covering the picture.
    func browseChrome(showingAdd: Binding<Bool>, offlineNotice: Bool = true, @ViewBuilder lead: () -> some View = { EmptyView() }) -> some View {
        modifier(BrowseChrome(showingAdd: showingAdd, offlineNotice: offlineNotice, lead: lead()))
    }
}

private struct BrowseChrome<Lead: View>: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var showingAdd: Bool
    let offlineNotice: Bool
    let lead: Lead
    @State private var showingActivity = false
    @State private var addAfterActivity = false
    @State private var importBeforeAdd: UUID?

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                // With nothing cached the page itself says the Mac is away.
                if !model.items.isEmpty {
                    if model.libraryNeedsRetry { LibraryRetryNotice() }
                    else if offlineNotice { OfflineNotice() }
                }
            }
            .toolbar {
                // Also expose recovery when the missing task list cannot
                // give the toolbar a task to show.
                if model.leadTask != nil || model.saver.isCopying || SpeechJobs.shared.visible || model.videoImport.visible ||
                    model.taskFeed == .needsReconnect {
                    ToolbarItem(placement: .topBarTrailing) {
                        ActivityButton(task: model.leadTask) { showingActivity = true }
                    }
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                // The extra button acts on the videos, so it waits for some.
                if Lead.self != EmptyView.self, !model.items.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) { lead }
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                // Add and the Mac: the same size, one glass group.
                ToolbarItem(placement: .topBarTrailing) {
                    Button("添加视频", systemImage: "plus") { showingAdd = true }
                }
                MacToolbar()
            }
            .sheet(isPresented: $showingAdd) { AddLinkSheet() }
            .onChange(of: showingAdd) { _, open in
                // An import started in Add goes on in Tasks, where it asks.
                if open { importBeforeAdd = model.videoImport.run }
                else if importBeforeAdd != model.videoImport.run { showingActivity = true }
            }
            .modifier(ImportStaysAwake(busy: model.videoImport.busy))
            .sheet(isPresented: $showingActivity, onDismiss: openAddAfterActivity) {
                ActivityView(onAdd: { addAfterActivity = true })
            }
    }

    /// Tasks asks to reopen the same Add flow, never a sheet over Tasks.
    private func openAddAfterActivity() {
        guard addAfterActivity else { return }
        addAfterActivity = false
        showingAdd = true
    }
}

private extension AppModel {
    /// Pull to refresh: fetch again, or try to reach the Mac when it is away.
    func pullToRefresh() async {
        if isOnline { await refreshLibrary() } else { connect() }
    }
}

/// What a page shows when there is no video to show: one line, and at most
/// one thing to do about it.
private struct LibraryPlaceholder: View {
    @Environment(AppModel.self) private var model
    /// Opens the add sheet; nil where the page has no add button.
    var add: (() -> Void)? = nil

    var body: some View {
        switch model.link {
        case .offline:
            ContentUnavailableView {
                Label(model.offlineTitle, systemImage: "laptopcomputer.slash")
            } actions: {
                if model.canRetry { Button("重试") { model.connect() } }
            }
        case .connecting:
            ProgressView("正在连接 Mac")
        case .online where model.libraryUnavailable:
            ContentUnavailableView {
                Label("资料库未能加载", systemImage: "film.stack")
            } description: {
                Text("Mac 已连接，暂时无法读取资料库。")
            } actions: {
                Button("重试") { model.retryLibrary() }
                    .accessibilityLabel("重试加载 Mac 资料库")
                    .accessibilityIdentifier("library.retry")
            }
        case .online where model.library == nil:
            ProgressView("正在读取 Mac 资料库")
        case .online, .unpaired:
            ContentUnavailableView {
                Label("还没有视频", systemImage: "film.stack")
            } description: {
                if model.pairing == nil { Text("添加视频链接就能在线观看。\n也可以在设置中连接 Mac。") }
            } actions: {
                if let add {
                    Button("添加视频", action: add)
                        .primaryButton()
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if model.libraryNeedsRetry { LibraryRetryNotice() }
            }
        }
    }
}

/// The current snapshot and locally saved videos stay usable while reading fails.
private struct LibraryRetryNotice: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        HStack {
            Label(model.libraryUnavailable ? "Mac 资料库未能加载" : "Mac 资料库未能更新",
                  systemImage: "film.stack")
            Spacer(minLength: 8)
            Button { model.retryLibrary() } label: {
                Text("重试").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("重试加载 Mac 资料库")
            .accessibilityIdentifier("library.retry")
            .disabled(model.libraryIsReading)
        }
        .font(.footnote)
        .padding(.horizontal, Theme.margin)
        .background(.regularMaterial)
    }
}

// MARK: - Home

/// What Home shows, worked out once per refresh from the library and the
/// watch positions: a few featured videos, then 继续观看, 正在处理 while the
/// Mac works, 最近添加, and 置顶 once something is pinned. Tags are a filter
/// in 资料库, not rows here.
private struct HomeShelves {
    struct Row: Identifiable {
        let kind: ShelfKind
        let items: [RemoteItem]
        /// How many videos its full list holds.
        let total: Int
        var id: ShelfKind { kind }
    }

    static let featuredLimit = 5
    /// The most cards a row holds; its 全部 has the rest.
    static let rowLimit = 20

    /// The featured pages: the video last left part way, then the newest,
    /// each with a picture and playable on this phone.
    let featured: [RemoteItem]
    let rows: [Row]
    private let resumable: [RemoteItem]
    private let processing: [RemoteItem]
    private let ready: [RemoteItem]

    @MainActor
    init(model: AppModel) {
        let newestFirst = model.items.sorted { $0.addedAt > $1.addedAt }
        let ready = newestFirst.filter { $0.state == .ready }
        let processing = model.processingItems.sorted { $0.addedAt > $1.addedAt }
        // Only a real resume point counts, by the player's own rule. A video
        // whose subtitles are being made again stays here: it still plays.
        // A shelf dismissal leaves that very same resume point available elsewhere.
        let resumable = newestFirst
            .filter {
                ($0.state == .ready || $0.canPlayOnPhone) && model.resumePoint(for: $0) != nil
                    && !model.history(for: $0).isDismissedFromContinueWatching($0.id)
            }
            .sorted { Self.savedAt($0, model) > Self.savedAt($1, model) }
        self.ready = ready
        self.processing = processing
        self.resumable = resumable

        var featured: [RemoteItem] = []
        for item in Array(resumable.prefix(1)) + ready
        where featured.count < Self.featuredLimit && item.coverRevision != nil && item.canPlayOnPhone
            && !featured.contains(where: { $0.id == item.id }) {
            featured.append(item)
        }
        self.featured = featured

        // The rows are lists to find things in: each holds all of its kind,
        // featured or not.
        var rows: [Row] = []
        func add(_ kind: ShelfKind, _ items: [RemoteItem]) {
            guard !items.isEmpty else { return }
            rows.append(Row(kind: kind, items: Array(items.prefix(Self.rowLimit)), total: items.count))
        }
        add(.continueWatching, resumable)
        add(.processing, processing)
        add(.recent, ready)
        add(.pinned, ready.filter(\.isPinned))
        self.rows = rows
    }

    /// Everything that belongs to a shelf, for its full list.
    func all(_ kind: ShelfKind) -> [RemoteItem] {
        switch kind {
        case .continueWatching: return resumable
        case .processing: return processing
        case .recent: return ready
        case .pinned: return ready.filter(\.isPinned)
        case let .tag(name): return ready.filter { $0.tags.contains(name) }
        }
    }

    @MainActor
    private static func savedAt(_ item: RemoteItem, _ model: AppModel) -> Date {
        model.history(for: item).position(for: item.id)?.savedAt ?? .distantPast
    }
}

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.screenHeight) private var screenHeight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingAdd = false
    /// The featured page's words have scrolled up to the toolbar buttons.
    @State private var pastHero = false
    @AppStorage("welcome.completed.v1") private var welcomed = false
    @State private var guide = false
    @State private var addAfterGuide = false

    var body: some View {
        let shelves = HomeShelves(model: model)
        let hasHero = !shelves.featured.isEmpty
        Group {
            if model.items.isEmpty {
                LibraryPlaceholder { showingAdd = true }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if hasHero {
                            HeroCarousel(items: shelves.featured)
                        }
                        VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
                            ForEach(shelves.rows) { row in
                                Shelf(title: row.kind.title, items: row.items, total: row.total, kind: row.kind)
                            }
                            if model.processingUnconfirmed, model.items.contains(where: { $0.state == .processing }) {
                                Text("处理状态未确认")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, Theme.margin)
                            }
                        }
                        // A shelf that comes or goes (正在处理 once the last
                        // task is done) fades while the rest close up,
                        // rather than the page jumping under a finger.
                        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: shelves.rows.map(\.kind))
                    }
                    .padding(.bottom, Theme.sectionSpacing)
                }
                // The featured picture starts at the top of the screen, under
                // the status bar and the toolbar buttons, as on a TV app.
                .ignoresSafeArea(edges: hasHero ? .top : [])
                .onScrollGeometryChange(for: Bool.self) { geo in
                    // About when the title on the picture reaches the
                    // buttons: the picture's height, less the words'.
                    let scrolled = geo.contentOffset.y + geo.contentInsets.top
                    return scrolled > HeroCarousel.height(screen: screenHeight) - 200
                } action: { _, past in
                    withAnimation(.easeInOut(duration: 0.2)) { pastHero = past }
                }
                // Nothing over the picture while it is under the bars: its
                // own shade carries the status bar. Once the words
                // would run under the buttons, a solid bar.
                .scrollEdgeEffectHidden(hasHero && !pastHero, for: .top)
                .scrollEdgeEffectStyle(hasHero ? .hard : .automatic, for: .top)
                .refreshable { await model.pullToRefresh() }
                .reportsPageTop()
            }
        }
        // The picture is the page's title; once it has gone the bar names the page.
        .navigationTitle(hasHero && !pastHero ? "" : "首页")
        .navigationBarTitleDisplayMode(hasHero ? .inline : .large)
        .browseChrome(showingAdd: $showingAdd, offlineNotice: !hasHero)
        .onAppear {
            if !welcomed, model.pairing == nil, model.items.isEmpty, model.pendingInvite == nil {
                model.setWelcomePairingNoticeVisible(true)
                guide = true
            } else {
                model.setWelcomePairingNoticeVisible(false)
                if model.pairing != nil || !model.items.isEmpty { welcomed = true }
            }
        }
        .sheet(isPresented: $guide, onDismiss: {
            model.setWelcomePairingNoticeVisible(false)
            welcomed = true
            if addAfterGuide { addAfterGuide = false; showingAdd = true }
        }) {
            WelcomeGuide { addAfterGuide = true }
        }
        .onChange(of: model.pairing != nil || model.pendingInvite != nil) { _, pairing in
            if pairing { guide = false }
        }
    }
}

/// The full list behind a shelf's 全部, or a tag from the search page.
private struct ShelfPage: View {
    @Environment(AppModel.self) private var model
    let kind: ShelfKind

    var body: some View {
        let items = HomeShelves(model: model).all(kind)
        let unconfirmed = kind == .processing && model.processingUnconfirmed
        Group {
            if items.isEmpty {
                ContentUnavailableView {
                    Label(unconfirmed ? "处理状态未确认" : "这里没有视频了",
                          systemImage: unconfirmed ? "clock" : "film.stack")
                } actions: {
                    if unconfirmed, model.canCheckProcessing {
                        Button("检查状态") { model.checkProcessing() }
                    }
                }
            } else {
                ScrollView {
                    if unconfirmed {
                        Text("部分处理状态未确认").font(.footnote).foregroundStyle(.secondary)
                    }
                    ItemGrid(items: items, sourceKey: "list.\(kind.sourceKey)", kind: kind)
                        .padding(.bottom, Theme.sectionSpacing)
                }
                .refreshable { await model.pullToRefresh() }
                .reportsPageTop()
            }
        }
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Library

struct LibraryView: View {
    enum Filter: String, CaseIterable, Identifiable {
        // What a person asks of a library: what is left to watch.
        case all = "全部", unwatched = "未看", pinned = "置顶", processing = "正在处理"
        var id: String { rawValue }
    }

    enum Sort: String, CaseIterable, Identifiable {
        case added = "最近添加", title = "标题"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @State private var filter = Filter.all
    @State private var sort = Sort.added
    /// One tag to show, or every video.
    @State private var tag: String?
    @State private var showingAdd = false

    var body: some View {
        let shown = shown
        let unconfirmed = filter == .processing && model.processingUnconfirmed
        Group {
            if model.items.isEmpty {
                LibraryPlaceholder { showingAdd = true }
            } else if shown.isEmpty {
                ContentUnavailableView {
                    Label(unconfirmed ? "处理状态未确认" : emptyTitle, systemImage: unconfirmed ? "clock" : emptySymbol)
                } actions: {
                    if unconfirmed, model.canCheckProcessing {
                        Button("检查状态") { model.checkProcessing() }
                    }
                    Button("清除筛选") {
                        filter = .all
                        tag = nil
                    }
                    .buttonStyle(.glass)
                    // Clear of the title: with no description under it,
                    // the button sat only a few points below.
                    .padding(.top, 12)
                }
            } else {
                ScrollView {
                    if unconfirmed {
                        Text("部分处理状态未确认").font(.footnote).foregroundStyle(.secondary)
                    }
                    // The sort already says what is new; headings would only cut the grid up.
                    ItemGrid(items: shown, sourceKey: "library")
                        .padding(.bottom, Theme.sectionSpacing)
                }
                .refreshable { await model.pullToRefresh() }
                .reportsPageTop()
            }
        }
        .navigationTitle("资料库")
        .onChange(of: model.openedLibrary) { filter = .all; tag = nil; sort = .added }
        // What the grid is narrowed to, under the title, while it shows
        // something; an empty page says it itself.
        .navigationSubtitle(shown.isEmpty ? "" : narrowedTo ?? "")
        .browseChrome(showingAdd: $showingAdd) { filterMenu }
        .onChange(of: tags) { _, now in
            // A tag no video has any more filters nothing.
            if let tag, !now.contains(tag) { self.tag = nil }
        }
    }

    private var filterMenu: some View {
        Menu {
            // Ticked rows rather than inline pickers: a menu shows the
            // headings of plain sections only.
            Section("显示") {
                ForEach(Filter.allCases) { choice($0.rawValue, $0, in: $filter) }
            }
            if !tags.isEmpty {
                Section {
                    // One row that opens the tags, its current one under it.
                    Picker(selection: $tag) {
                        Text("全部标签").tag(String?.none)
                        ForEach(tags, id: \.self) { Text($0).tag(Optional($0)) }
                    } label: {
                        Text("标签")
                        Text(tag ?? "全部")
                    }
                    .pickerStyle(.menu)
                }
            }
            Section("排序") {
                ForEach(Sort.allCases) { choice($0.rawValue, $0, in: $sort) }
            }
        } label: {
            // Filled while a filter is on, so a short list explains itself.
            Label("筛选和排序", systemImage: narrowedTo == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
    }

    /// One choice of several, ticked while it is the current one.
    private func choice<Value: Hashable>(_ title: String, _ value: Value, in selection: Binding<Value>) -> some View {
        Toggle(title, isOn: Binding(
            get: { selection.wrappedValue == value },
            set: { if $0 { selection.wrappedValue = value } }
        ))
    }

    /// "未看 · 音乐": what the grid is narrowed to; nil when it shows all.
    private var narrowedTo: String? {
        let parts = [filter == .all ? nil : filter.rawValue, tag].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The thing filtered for, so the empty page says what it looked for.
    private var emptySymbol: String {
        if tag != nil { return "tag" }
        switch filter {
        case .all: return "line.3.horizontal.decrease"
        case .unwatched: return "circle"
        case .pinned: return "pin"
        case .processing: return "gearshape.2"
        }
    }

    private var emptyTitle: String {
        switch (filter, tag) {
        case (.all, let tag?): return "没有标签为“\(tag)”的视频"
        case (_, nil): return "没有\(filter.rawValue)的视频"
        default: return "没有符合筛选的视频"
        }
    }

    /// Every tag in the library, by name.
    private var tags: [String] {
        Set(model.items.flatMap(\.tags)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var shown: [RemoteItem] {
        let candidates = filter == .processing ? model.processingItems : model.items
        let filtered = candidates.filter { item in
            if let tag, !item.tags.contains(tag) { return false }
            switch filter {
            case .all, .processing: return true
            case .unwatched: return item.state == .ready && !model.history(for: item).isWatched(item.id)
            case .pinned: return item.isPinned
            }
        }
        switch sort {
        case .added: return filtered.sorted { $0.addedAt > $1.addedAt }
        case .title: return filtered.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }
}

// MARK: - Search

struct SearchView: View {
    @Environment(AppModel.self) private var model
    let query: String

    var body: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if model.items.isEmpty {
                LibraryPlaceholder()
            } else if text.isEmpty {
                if ready.isEmpty {
                    // Nothing ready yet, so nothing to suggest; tags come
                    // from ready videos too. Leave the results area blank.
                    Color.clear
                } else {
                    // Before typing: the newest videos in the same rows the
                    // results use, and the tags for someone who forgot the name.
                    suggestions
                }
            } else {
                let results = results(for: text)
                if results.isEmpty {
                    ContentUnavailableView("没有找到“\(text)”", systemImage: "magnifyingglass")
                } else {
                    List(results) { item in
                        ItemRow(item: item, sourceID: "search.results.\(item.id)")
                            // No line between the search field and the first result.
                            .listRowSeparator(item.id == results.first?.id ? .hidden : .automatic, edges: .top)
                    }
                    .listStyle(.plain)
                    .scrollDismissesKeyboard(.immediately)
                    .reportsPageTop()
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if !model.items.isEmpty, model.libraryNeedsRetry { LibraryRetryNotice() }
                if text.isEmpty {
                    // Keep the native field and its VoiceOver prompt. This separate
                    // line makes the supported fields legible without tinting glass.
                    Text("可搜标题、来源或标签")
                        .font(.subheadline)
                        .foregroundStyle(Color(uiColor: .label))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .background(Color(uiColor: .systemBackground), ignoresSafeAreaEdges: [])
                        .accessibilityIdentifier("search.scope.hint")
                }
            }
        }
        .navigationTitle("搜索")
        // The same every time: left to itself the title came up small the
        // first time and large after a search was cancelled, and the field
        // jumped between the two. Asking for large changed nothing on the
        // first visit, so it stays small, the field high up, ready to type.
        .navigationBarTitleDisplayMode(.inline)
    }

    private var suggestions: some View {
        List {
            Section(ShelfKind.recent.title) {
                ForEach(ready.prefix(6)) { item in
                    ItemRow(item: item, sourceID: "search.recent.\(item.id)")
                }
            }
            if !tags.isEmpty {
                Section("标签") {
                    ForEach(tags, id: \.self) { tag in
                        NavigationLink(value: ShelfKind.tag(tag)) {
                            Label(tag, systemImage: "tag")
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        // Like the results: scrolling means looking, so the keyboard goes.
        .scrollDismissesKeyboard(.immediately)
        .reportsPageTop()
    }

    private var ready: [RemoteItem] {
        model.items.filter { $0.state == .ready }.sorted { $0.addedAt > $1.addedAt }
    }

    /// The tags a tag page can show, i.e. on ready videos.
    private var tags: [String] {
        Set(ready.flatMap(\.tags)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Title, site and tags, the three things a person remembers a video by.
    private func results(for text: String) -> [RemoteItem] {
        model.items.filter { item in
            item.title.localizedStandardContains(text)
                || item.site?.localizedStandardContains(text) == true
                || item.tags.contains { $0.localizedStandardContains(text) }
        }
    }
}
