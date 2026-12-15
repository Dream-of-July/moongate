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
                BrowseStack { SearchView(query: query) }
                    .searchable(text: $query, prompt: "搜索视频")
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
    func browseChrome(showingAdd: Binding<Bool>, @ViewBuilder lead: () -> some View = { EmptyView() }) -> some View {
        modifier(BrowseChrome(showingAdd: showingAdd, lead: lead()))
    }
}

private struct BrowseChrome<Lead: View>: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var showingAdd: Bool
    let lead: Lead
    @State private var showingMac = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                // With nothing cached the page itself says the Mac is away.
                if !model.items.isEmpty { OfflineNotice() }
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
                MacToolbar(showingMac: $showingMac)
            }
            .sheet(isPresented: $showingAdd) { AddLinkSheet() }
            .sheet(isPresented: $showingMac) { MacSheet() }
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
                Label("Mac 未连接", systemImage: "laptopcomputer.slash")
            } actions: {
                Button("重试") { model.connect() }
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
                }
            }
        }
    }
}

// MARK: - Home

/// What Home shows, worked out once per refresh from the library and the
/// watch positions.
private struct HomeShelves {
    struct Row: Identifiable {
        let kind: ShelfKind
        let items: [RemoteItem]
        var id: ShelfKind { kind }
    }

    let hero: RemoteItem?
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

        // The hero needs a picture and has to play on this phone.
        let featured = (resumable + ready).first { $0.coverRevision != nil && $0.canPlayOnPhone }
        hero = featured

        var rows: [Row] = []
        let continuing = resumable.filter { $0.id != featured?.id }
        if !continuing.isEmpty { rows.append(Row(kind: .continueWatching, items: continuing)) }
        if !processing.isEmpty { rows.append(Row(kind: .processing, items: processing)) }
        // Short shelves are noise, but a small library must stay reachable:
        // 最近添加 stays as long as it holds anything the hero does not.
        let recent = Array(ready.prefix(12))
        if recent.count >= 3 || recent.contains(where: { $0.id != featured?.id }) {
            rows.append(Row(kind: .recent, items: recent))
        }
        let pinned = ready.filter(\.isPinned)
        if pinned.count >= 3 { rows.append(Row(kind: .pinned, items: pinned)) }
        let tags = Set(ready.flatMap(\.tags)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for tag in tags {
            let tagged = ready.filter { $0.tags.contains(tag) }
            if tagged.count >= 3 { rows.append(Row(kind: .tag(tag), items: tagged)) }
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
                            Shelf(title: row.kind.title, items: row.items, kind: row.kind)
                        }
                    }
                    .padding(.bottom, Theme.sectionSpacing)
                }
                .refreshable { await model.pullToRefresh() }
            }
        }
        // The hero is the page's title; without one the page needs a name.
        .navigationTitle(shelves.hero == nil ? "首页" : "")
        .navigationBarTitleDisplayMode(shelves.hero == nil ? .large : .inline)
        .browseChrome(showingAdd: $showingAdd)
    }
}

/// The featured video: its picture whole, its name, and Play.
private struct HomeHero: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let item: RemoteItem

    @State private var player = PlaybackLauncher()
    /// Glyph box of the round button; grows with text size.
    @ScaledMetric(relativeTo: .headline) private var glyphSide: CGFloat = 34

    private var route: ItemRoute { ItemRoute(itemID: item.id, sourceID: "home.hero.\(item.id)") }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // The width offered sets the size; the picture only fills it, so
            // nothing here depends on the image or on the scroll view's width.
            NavigationLink(value: route) {
                ItemArtwork(item: item, sourceID: route.sourceID)
            }
            .buttonStyle(PressableCard())
            .accessibilityHidden(true)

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
                if let note = player.message ?? (model.isOnline ? nil : "Mac 未连接") {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, Theme.margin)
        }
        .background { if !reduceTransparency { backdrop } }
    }

    private var actions: some View {
        let left = model.remainingWords(for: item)
        return HStack(spacing: 12) {
            Button {
                player.play(item, model: model)
            } label: {
                VStack(spacing: 2) {
                    HStack(spacing: 8) {
                        if player.isStarting {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "play.fill")
                        }
                        Text(left == nil ? "播放" : "继续播放")
                    }
                    .font(.headline)
                    if let left {
                        Text(left).font(.caption2).opacity(0.85)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: glyphSide)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .frame(maxWidth: Theme.maxButtonWidth)
            .disabled(!model.isOnline || player.isStarting)
            .accessibilityLabel(left == nil ? "播放" : "继续播放")
            .accessibilityValue(left ?? "")

            NavigationLink(value: route) {
                Image(systemName: "info")
                    .font(.headline)
                    .frame(width: glyphSide, height: glyphSide)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityLabel("详情")
        }
    }

    /// The same picture, blurred and washed toward the page colour, running
    /// up under the status bar and fading out below the buttons. It ties
    /// the picture to the page without cropping the picture itself. The wash
    /// follows the appearance, so the text over it stays readable in both.
    private var backdrop: some View {
        CoverImage(item: item, points: 200)
            .blur(radius: 50, opaque: true)
            .overlay { Color(.systemBackground).opacity(0.55) }
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 96)
                }
            }
            // Far enough up to cover the bars and a pull-down.
            .padding(.top, -600)
            .padding(.bottom, -Theme.sectionSpacing)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A full-width 16:9 picture that the detail page can zoom out of.
private struct ItemArtwork: View {
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    let item: RemoteItem
    let sourceID: String

    var body: some View {
        let box = Color.clear
            .aspectRatio(Theme.cardAspect, contentMode: .fit)
            .overlay { CoverImage(item: item, points: 430) }
            .clipped()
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
        case all = "全部", ready = "可以播放", processing = "处理中", pinned = "置顶"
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
                    ItemGrid(groups: groups(shown), sourceKey: "library")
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
            case .ready: return item.state == .ready
            case .processing: return item.state != .ready
            case .pinned: return item.isPinned
            }
        }
        switch sort {
        case .added: return filtered.sorted { $0.addedAt > $1.addedAt }
        case .title: return filtered.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }

    /// By date the grid reads 今天 / 本周 / 本月 / 更早; a lone group needs
    /// no heading, and neither does a list sorted by title.
    private func groups(_ items: [RemoteItem]) -> [ItemGroup] {
        guard sort == .added else { return [ItemGroup(title: nil, items: items)] }
        let calendar = Calendar.current
        let now = Date()
        let names = ["今天", "本周", "本月", "更早"]
        var buckets: [[RemoteItem]] = Array(repeating: [], count: names.count)
        for item in items {
            let index: Int
            if calendar.isDate(item.addedAt, inSameDayAs: now) {
                index = 0
            } else if calendar.isDate(item.addedAt, equalTo: now, toGranularity: .weekOfYear) {
                index = 1
            } else if calendar.isDate(item.addedAt, equalTo: now, toGranularity: .month) {
                index = 2
            } else {
                index = 3
            }
            buckets[index].append(item)
        }
        let groups = zip(names, buckets).filter { !$0.1.isEmpty }.map { ItemGroup(title: $0.0, items: $0.1) }
        return groups.count > 1 ? groups : [ItemGroup(title: nil, items: items)]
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
                // Something to tap before typing: the newest videos.
                ScrollView {
                    ItemGrid(groups: [ItemGroup(title: ShelfKind.recent.title, items: recent)], sourceKey: "search.recent")
                        .padding(.bottom, Theme.sectionSpacing)
                }
            } else {
                let results = results(for: text)
                if results.isEmpty {
                    ContentUnavailableView("没有找到“\(text)”", systemImage: "magnifyingglass")
                } else {
                    ScrollView {
                        ItemGrid(items: results, sourceKey: "search.results")
                            .padding(.bottom, Theme.sectionSpacing)
                    }
                    .scrollDismissesKeyboard(.immediately)
                }
            }
        }
        .navigationTitle("搜索")
    }

    private var recent: [RemoteItem] {
        Array(model.items.filter { $0.state == .ready }.sorted { $0.addedAt > $1.addedAt }.prefix(12))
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
