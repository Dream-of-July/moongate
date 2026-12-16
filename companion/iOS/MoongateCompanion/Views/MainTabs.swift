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

/// One tab's navigation: the pages every tab can push, the namespace its
/// cards zoom in, and a way to push a detail page from a menu.
private struct BrowseStack<Root: View>: View {
    @Namespace private var namespace
    @State private var path = NavigationPath()
    @ViewBuilder var root: Root

    var body: some View {
        NavigationStack(path: $path) {
            root
                .navigationDestination(for: ItemRoute.self) { route in
                    ItemDetailView(itemID: route.itemID)
                        .navigationTransition(.zoom(sourceID: route.sourceID, in: namespace))
                }
                .navigationDestination(for: ShelfKind.self) { kind in
                    ShelfPage(kind: kind)
                }
        }
        // On the stack, not the root, so pushed pages get them too.
        .environment(\.itemZoomNamespace, namespace)
        .environment(\.openItem, OpenItemAction { path.append($0) })
    }
}

// MARK: - Shared chrome

private extension View {
    /// The toolbar and sheets 首页 and 资料库 share: add a video, the Mac's
    /// state, and the offline line. `lead` is an extra button before them.
    /// `offlineNotice` false where a picture runs under the bars: the page
    /// says it under its Play button instead of covering the picture.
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
                }
                if model.canAddVideos {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("添加视频", systemImage: "plus") { showingAdd = true }
                    }
                }
                // The Mac's state is a different kind of thing: its own capsule.
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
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
/// watch positions. The hero shows once: no shelf repeats it.
private struct HomeShelves {
    struct Row: Identifiable {
        let kind: ShelfKind
        let items: [RemoteItem]
        /// How many videos its full list holds, the hero left out.
        let total: Int
        var id: ShelfKind { kind }
    }

    /// Up to this many ready videos, Home is one grid instead of shelves.
    static let gridLimit = 8

    let hero: RemoteItem?
    let rows: [Row]
    /// A small library: every ready video but the hero, under 最近添加.
    let grid: [RemoteItem]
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

        // The hero needs a picture and has to play on this phone.
        let featured = (resumable + ready).first { $0.coverRevision != nil && $0.canPlayOnPhone }
        hero = featured
        let rest = ready.filter { $0.id != featured?.id }

        var rows: [Row] = []
        let continuing = resumable.filter { $0.id != featured?.id }
        if !continuing.isEmpty { rows.append(Row(kind: .continueWatching, items: continuing, total: continuing.count)) }
        if !processing.isEmpty { rows.append(Row(kind: .processing, items: processing, total: processing.count)) }

        guard ready.count > Self.gridLimit else {
            grid = rest
            self.rows = rows
            return
        }
        grid = []
        rows.append(Row(kind: .recent, items: Array(rest.prefix(12)), total: rest.count))
        // Short shelves are noise; everything is still under 最近添加.
        let pinned = rest.filter(\.isPinned)
        if pinned.count >= 3 { rows.append(Row(kind: .pinned, items: pinned, total: pinned.count)) }
        let tags = Set(rest.flatMap(\.tags)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for tag in tags {
            let tagged = rest.filter { $0.tags.contains(tag) }
            if tagged.count >= 3 { rows.append(Row(kind: .tag(tag), items: tagged, total: tagged.count)) }
        }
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
    /// The featured picture has scrolled out from under the toolbar buttons.
    @State private var pastHero = false

    var body: some View {
        let shelves = HomeShelves(model: model)
        Group {
            if model.items.isEmpty {
                LibraryPlaceholder { showingAdd = true }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
                        if let hero = shelves.hero {
                            // A new featured video starts with a clean play state.
                            HomeHero(item: hero).id(hero.id)
                        }
                        ForEach(shelves.rows) { row in
                            Shelf(title: row.kind.title, items: row.items, total: row.total, kind: row.kind)
                        }
                        if !shelves.grid.isEmpty {
                            // Everything is already here, so the heading opens nothing.
                            ItemGrid(
                                groups: [ItemGroup(title: ShelfKind.recent.title, items: shelves.grid)],
                                sourceKey: ShelfKind.recent.sourceKey, kind: .recent
                            )
                        }
                    }
                    .padding(.bottom, Theme.sectionSpacing)
                }
                // The featured picture starts at the top of the screen, under
                // the status bar and the two toolbar buttons, as on a TV app.
                .ignoresSafeArea(edges: shelves.hero == nil ? [] : .top)
                .onScrollGeometryChange(for: Bool.self) { geo in
                    let scrolled = geo.contentOffset.y + geo.contentInsets.top
                    return scrolled > geo.containerSize.width / Theme.cardAspect
                } action: { _, past in
                    withAnimation(.easeInOut(duration: 0.2)) { pastHero = past }
                }
                // As on the details page: a soft fade while the picture is under
                // the buttons, a solid bar once titles would scroll under them.
                .scrollEdgeEffectStyle(shelves.hero != nil && !pastHero ? .soft : .hard, for: .top)
                .refreshable { await model.pullToRefresh() }
            }
        }
        // The hero is the page's title; without one the page needs a name.
        .navigationTitle(shelves.hero == nil ? "首页" : "")
        .navigationBarTitleDisplayMode(shelves.hero == nil ? .large : .inline)
        .browseChrome(showingAdd: $showingAdd, offlineNotice: shelves.hero == nil)
    }
}

/// The featured video: its picture whole, its name, and Play.
private struct HomeHero: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem

    @State private var player = PlaybackLauncher()
    /// Smallest height of the Play label; grows with text size.
    @ScaledMetric(relativeTo: .headline) private var glyphSide: CGFloat = 34

    private var route: ItemRoute { ItemRoute(itemID: item.id, sourceID: "home.hero.\(item.id)") }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // The width offered sets the size; the picture only fills it, so
            // nothing here depends on the image or on the scroll view's width.
            // The cover is the way into the details: no second button for it.
            NavigationLink(value: route) {
                ItemArtwork(item: item, sourceID: route.sourceID)
            }
            .buttonStyle(PressableCard())
            // The title follows right below; saying it here too reads it twice.
            .accessibilityLabel("查看详情")

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.title2.bold())
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    let info = RemoteWording.infoLine(item)
                    if !info.isEmpty {
                        Text(info)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                actions
                // Why Play is grey, in Play's own place: the page has no
                // top notice while the picture runs under the bars.
                if let note = player.message {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if !model.isOnline {
                    OfflineLine()
                }
            }
            .padding(.horizontal, Theme.margin)
        }
    }

    private var actions: some View {
        let resumes = model.resumePoint(for: item) != nil
        let short = resumes ? "继续播放" : "播放"
        return Button {
            player.play(item, model: model)
        } label: {
            HStack(spacing: 8) {
                if player.isStarting {
                    ProgressView().tint(Color(.systemBackground))
                } else {
                    Image(systemName: "play.fill")
                }
                ViewThatFits(in: .horizontal) {
                    Text(model.playTitle(for: item))
                    Text(short)
                }
                .lineLimit(1)
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: glyphSide)
        }
        .primaryButton()
        .frame(maxWidth: Theme.maxButtonWidth)
        .disabled(!model.isOnline || player.isStarting)
        .accessibilityLabel(short)
        .accessibilityValue(model.remainingWords(for: item) ?? "")
    }
}

/// A full-width 16:9 picture that the detail page can zoom out of. The
/// system extends it, blurred, into the bars above, so the page starts at
/// the top of the screen without cropping the picture.
private struct ItemArtwork: View {
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let item: RemoteItem
    let sourceID: String

    var body: some View {
        let box = Color.clear
            .aspectRatio(Theme.cardAspect, contentMode: .fit)
            .overlay { CoverImage(item: item, points: 430) }
            .clipped()
            .backgroundExtensionEffect(isEnabled: !reduceTransparency)
        if let zoomNamespace {
            box.matchedTransitionSource(id: sourceID, in: zoomNamespace)
        } else {
            box
        }
    }
}

/// The full list behind a shelf's title.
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
    @State private var showingAdd = false

    var body: some View {
        let shown = shown
        Group {
            if model.items.isEmpty {
                LibraryPlaceholder { showingAdd = true }
            } else if shown.isEmpty {
                ContentUnavailableView {
                    Label("没有\(filter.rawValue)的视频", systemImage: "line.3.horizontal.decrease")
                } actions: {
                    Button("清除筛选") { filter = .all }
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
        .browseChrome(showingAdd: $showingAdd) { filterMenu }
    }

    private var filterMenu: some View {
        Menu {
            Picker("显示", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("排序", selection: $sort) {
                ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            // Filled while a filter is on, so a short list explains itself.
            Label("筛选和排序", systemImage: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
    }

    private var shown: [RemoteItem] {
        let filtered = model.items.filter { item in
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
                        ItemRowLink(item: item, sourceID: "search.results.\(item.id)")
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
                    ItemRowLink(item: item, sourceID: "search.recent.\(item.id)")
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
