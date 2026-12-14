import MoongateRemoteCore
import SwiftUI

struct MainTabs: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    var body: some View {
        TabView {
            Tab("首页", systemImage: "play.tv") {
                HomeView()
            }
            Tab("资料库", systemImage: "square.grid.2x2") {
                LibraryView()
            }
            Tab(role: .search) {
                SearchView(query: $query)
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
    }
}

/// Shared toolbar: the Mac's state, which opens the device sheet.
struct MacToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model
    @Binding var showingMac: Bool

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { showingMac = true } label: {
                Image(systemName: "laptopcomputer")
                    .overlay(alignment: .bottomTrailing) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 7, height: 7)
                            .offset(x: 3, y: 2)
                    }
            }
            .accessibilityLabel(accessibilityText)
        }
    }

    private var dotColor: Color {
        switch model.link {
        case .online: return .green
        case .connecting: return .orange
        case .offline, .unpaired: return .gray
        }
    }

    private var accessibilityText: String {
        switch model.link {
        case .online: return "Mac 已连接"
        case .connecting: return "正在连接 Mac"
        case .offline, .unpaired: return "Mac 不在线"
        }
    }
}

/// One line at the top when the Mac cannot be reached; the cached library
/// stays browsable under it.
struct OfflineNotice: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if case .offline = model.link {
            HStack(spacing: 10) {
                Image(systemName: "wifi.slash")
                Text("Mac 未连接").lineLimit(1)
                Spacer(minLength: 4)
                Button("重试") { model.connect() }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
            .font(.footnote)
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
        }
    }
}

/// Destinations every tab pushes the same way.
struct ItemNavigation: ViewModifier {
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        content.navigationDestination(for: RemoteItem.self) { item in
            ItemDetailView(itemID: item.id)
                .navigationTransition(.zoom(sourceID: item.id, in: namespace))
        }
    }
}

// MARK: - Home

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Namespace private var namespace
    @State private var showingMac = false

    var body: some View {
        NavigationStack {
            Group {
                if model.items.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 28) {
                            if let hero = featured {
                                HeroHeader(item: hero, namespace: namespace)
                            }
                            if !continueWatching.isEmpty {
                                Shelf(title: "继续观看", items: continueWatching, count: 6, span: 5, namespace: namespace)
                            }
                            if !processing.isEmpty {
                                Shelf(title: "正在准备", items: processing, namespace: namespace)
                            }
                            Shelf(title: "最近添加", items: Array(recent.prefix(20)), namespace: namespace)
                            if !pinned.isEmpty {
                                Shelf(title: "置顶", items: pinned, namespace: namespace)
                            }
                        }
                        .padding(.bottom, 32)
                    }
                    .ignoresSafeArea(edges: featured == nil ? [] : .top)
                    .refreshable { try? await model.refreshLibrary() }
                }
            }
            .safeAreaInset(edge: .top) { OfflineNotice() }
            .toolbar { MacToolbar(showingMac: $showingMac) }
            .sheet(isPresented: $showingMac) { MacSheet() }
            .modifier(ItemNavigation(namespace: namespace))
        }
    }

    @ViewBuilder private var emptyState: some View {
        switch model.link {
        case .connecting:
            ProgressView("正在连接 \(model.pairing?.hostName ?? "Mac")")
        case .offline:
            ContentUnavailableView {
                Label("Mac 未连接", systemImage: "laptopcomputer.slash")
            } description: {
                Text("确认 Mac 开着，并且月之门在运行。")
            } actions: {
                Button("重试") { model.connect() }.buttonStyle(.glass)
            }
        default:
            ContentUnavailableView("还没有视频", systemImage: "film.stack", description: Text("在 Mac 上用月之门下载的视频会出现在这里。"))
        }
    }

    private var ready: [RemoteItem] { model.items.filter { $0.state == .ready } }
    private var recent: [RemoteItem] { model.items.sorted { $0.addedAt > $1.addedAt } }
    private var pinned: [RemoteItem] { model.items.filter(\.isPinned) }
    private var processing: [RemoteItem] { model.items.filter { $0.state == .processing || $0.state == .needsAttention } }

    private var continueWatching: [RemoteItem] {
        model.items
            .filter { model.positions.position(for: $0.id) != nil }
            .sorted { (model.positions.position(for: $0.id)?.savedAt ?? .distantPast) > (model.positions.position(for: $1.id)?.savedAt ?? .distantPast) }
    }

    /// The video to come back to, else the newest one ready to watch.
    private var featured: RemoteItem? {
        (continueWatching.first ?? ready.max { $0.addedAt < $1.addedAt }).flatMap { $0.coverRevision == nil ? nil : $0 }
    }
}

/// Full-bleed cover with the title and one primary action, as the TV app
/// opens.
struct HeroHeader: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem
    let namespace: Namespace.ID
    @State private var player = PlaybackLauncher()

    var body: some View {
        let resume = model.positions.position(for: item.id)
        ZStack(alignment: .bottomLeading) {
            CoverImage(item: item, points: 430)
                .aspectRatio(4 / 5, contentMode: .fill)
                .containerRelativeFrame(.horizontal)
                .clipped()
                .overlay {
                    LinearGradient(
                        stops: [.init(color: .clear, location: 0.45), .init(color: Color(.systemBackground), location: 1)],
                        startPoint: .top, endPoint: .bottom
                    )
                }
            VStack(alignment: .leading, spacing: 12) {
                Text(item.title)
                    .font(.title.bold())
                    .lineLimit(2)
                HStack(spacing: 10) {
                    Button {
                        player.play(item, model: model)
                    } label: {
                        Label(resume == nil ? "播放" : "继续播放", systemImage: "play.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(!model.isOnline)

                    NavigationLink(value: item) {
                        Image(systemName: "info")
                            .font(.headline)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .accessibilityLabel("详情")
                    .matchedTransitionSource(id: item.id, in: namespace)
                }
                if let message = player.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text(ItemDetailView.metaLine(item)).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
        }
    }
}

// MARK: - Library

struct LibraryView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部", ready = "可播放", processing = "处理中", pinned = "置顶"
        var id: String { rawValue }
    }

    enum Sort: String, CaseIterable, Identifiable {
        case added = "最近添加", title = "标题"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @Namespace private var namespace
    @State private var filter = Filter.all
    @State private var sort = Sort.added
    @State private var showingMac = false

    var body: some View {
        NavigationStack {
            Group {
                if shown.isEmpty {
                    ContentUnavailableView(model.items.isEmpty ? "还没有视频" : "没有符合条件的视频", systemImage: "square.grid.2x2")
                } else {
                    ScrollView {
                        ItemGrid(items: shown, namespace: namespace)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 24)
                    }
                    .refreshable { try? await model.refreshLibrary() }
                }
            }
            .navigationTitle("资料库")
            .safeAreaInset(edge: .top) { OfflineNotice() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("显示", selection: $filter) {
                            ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Picker("排序", selection: $sort) {
                            ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        Image(systemName: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityLabel("筛选和排序")
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                MacToolbar(showingMac: $showingMac)
            }
            .sheet(isPresented: $showingMac) { MacSheet() }
            .modifier(ItemNavigation(namespace: namespace))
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
}

struct ItemGrid: View {
    let items: [RemoteItem]
    let namespace: Namespace.ID

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12, alignment: .top)], spacing: 20) {
            ForEach(items) { item in
                NavigationLink(value: item) {
                    ItemCard(item: item, width: 180)
                        .matchedTransitionSource(id: item.id, in: namespace)
                }
                .buttonStyle(PressableCard())
            }
        }
    }
}

// MARK: - Search

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @Namespace private var namespace
    @Binding var query: String

    var body: some View {
        NavigationStack {
            Group {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    ContentUnavailableView("搜索 Mac 上的视频", systemImage: "magnifyingglass", description: Text("按标题查找。"))
                } else if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    ScrollView {
                        ItemGrid(items: results, namespace: namespace)
                            .padding(.horizontal, 20)
                    }
                }
            }
            .navigationTitle("搜索")
            .modifier(ItemNavigation(namespace: namespace))
        }
        .searchable(text: $query, prompt: "标题")
    }

    private var results: [RemoteItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return model.items.filter { $0.title.localizedStandardContains(q) }
    }
}
