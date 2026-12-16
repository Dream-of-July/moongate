import MoongateRemoteCore
import SwiftUI

struct MainTabs: View {
    @State private var query = ""

    var body: some View {
        TabView {
            Tab("首页", systemImage: "house") {
                BrowseStack { HomeView() }
            }
            Tab("资料库", systemImage: "square.grid.2x2") {
                BrowseStack { LibraryView() }
            }
            Tab(role: .search) {
                BrowseStack {
                    SearchView(query: query)
                        // Only on this tab, and always shown: the tab exists
                        // to type, so the field is there the moment it opens.
                        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索视频")
                }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .activityAccessory()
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
        .sheet(item: $opener.info) { target in
            infoSheet(target)
        }
        // While the sheet is up, the sheet says it instead.
        .modifier(ProblemAlert(opener: opener, active: opener.info == nil))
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

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                // With nothing cached the page itself says the Mac is away.
                if offlineNotice, !model.items.isEmpty { OfflineNotice() }
            }
            .toolbar {
                // The extra button acts on the videos, so it waits for some.
                if Lead.self != EmptyView.self, !model.items.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) { lead }
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                // Add and the Mac: the same size, one glass group.
                if model.canAddVideos {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("添加视频", systemImage: "plus") { showingAdd = true }
                    }
                }
                MacToolbar()
            }
            .sheet(isPresented: $showingAdd) { AddLinkSheet() }
    }
}

private extension AppModel {
    /// The Mac said it takes new links from the phone.
    var canAddVideos: Bool { host?.capabilities.contains(.add) == true }

    /// Pull to refresh: fetch again, or try to reach the Mac when it is away.
    func pullToRefresh() async {
        if isOnline { try? await refreshLibrary() } else { connect() }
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
        case .online where model.library == nil:
            // Connected, the first list is on its way.
            ProgressView()
        case .online, .unpaired:
            ContentUnavailableView {
                Label("还没有视频", systemImage: "film.stack")
            } actions: {
                if let add, model.canAddVideos {
                    Button("添加视频", action: add)
                        .primaryButton()
                }
            }
        }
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
        let processing = newestFirst.filter { $0.state != .ready }
        // Only a real resume point counts, by the player's own rule.
        let resumable = ready
            .filter { model.resumePoint(for: $0) != nil }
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
        model.positions.position(for: item.id)?.savedAt ?? .distantPast
    }
}

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var showingAdd = false
    /// The featured page's words have scrolled up to the toolbar buttons.
    @State private var pastHero = false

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
                        }
                        // The first row starts where the blur is nearly gone.
                        .padding(.top, hasHero ? -HeroCarousel.fade / 2 : 0)
                    }
                    .padding(.bottom, Theme.sectionSpacing)
                }
                // The featured picture starts at the top of the screen, under
                // the status bar and the toolbar buttons, as on a TV app.
                .ignoresSafeArea(edges: hasHero ? .top : [])
                .onScrollGeometryChange(for: Bool.self) { geo in
                    // About when the title under the picture reaches the
                    // buttons: the picture's height, less the bar's.
                    let scrolled = geo.contentOffset.y + geo.contentInsets.top
                    return scrolled > geo.containerSize.width / Theme.cardAspect - 40
                } action: { _, past in
                    withAnimation(.easeInOut(duration: 0.2)) { pastHero = past }
                }
                // Nothing over the picture while it is under the bars: the
                // dark blur already carries the status bar. Once the words
                // would run under the buttons, a solid bar.
                .scrollEdgeEffectHidden(hasHero && !pastHero, for: .top)
                .scrollEdgeEffectStyle(hasHero ? .hard : .automatic, for: .top)
                .refreshable { await model.pullToRefresh() }
            }
        }
        // The picture is the page's title; once it has gone the bar names the page.
        .navigationTitle(hasHero && !pastHero ? "" : "首页")
        .navigationBarTitleDisplayMode(hasHero ? .inline : .large)
        .browseChrome(showingAdd: $showingAdd, offlineNotice: !hasHero)
    }
}

/// The full list behind a shelf's 全部, or a tag from the search page.
private struct ShelfPage: View {
    @Environment(AppModel.self) private var model
    let kind: ShelfKind

    var body: some View {
        let items = HomeShelves(model: model).all(kind)
        Group {
            if items.isEmpty {
                ContentUnavailableView("这里没有视频了", systemImage: "film.stack")
            } else {
                ScrollView {
                    ItemGrid(items: items, sourceKey: "list.\(kind.sourceKey)", kind: kind)
                        .padding(.bottom, Theme.sectionSpacing)
                }
                .refreshable { await model.pullToRefresh() }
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
        case all = "全部", unwatched = "未看", pinned = "置顶", processing = "处理中"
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
        Group {
            if model.items.isEmpty {
                LibraryPlaceholder { showingAdd = true }
            } else if shown.isEmpty {
                ContentUnavailableView {
                    Label(emptyTitle, systemImage: "line.3.horizontal.decrease")
                } actions: {
                    Button("清除筛选") {
                        filter = .all
                        tag = nil
                    }
                }
            } else {
                ScrollView {
                    // The sort already says what is new; headings would only cut the grid up.
                    ItemGrid(items: shown, sourceKey: "library")
                        .padding(.bottom, Theme.sectionSpacing)
                }
                .refreshable { await model.pullToRefresh() }
            }
        }
        .navigationTitle("资料库")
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
        let filtered = model.items.filter { item in
            if let tag, !item.tags.contains(tag) { return false }
            switch filter {
            case .all: return true
            case .unwatched: return item.state == .ready && !model.positions.isWatched(item.id)
            case .pinned: return item.isPinned
            case .processing: return item.state != .ready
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
                    // from ready videos too. Keep the field alone.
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
                }
            }
        }
        .navigationTitle("搜索")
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
