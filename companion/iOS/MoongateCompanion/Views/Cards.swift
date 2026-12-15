import MoongateRemoteCore
import SwiftUI

// MARK: - Cover

/// A cover from the Mac, or a quiet placeholder while it loads or when there
/// is none. It fills whatever space it is given and never sizes its
/// container: draw it as an overlay of a `Color.clear` with the wanted
/// aspect ratio. Content, so no glass.
struct CoverImage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var scale
    let item: RemoteItem
    var points: CGFloat = 200

    /// The last picture that loaded, with the video it belongs to. Kept so a
    /// refetch that fails (Mac away, cover changed) leaves the old picture up.
    @State private var kept: (itemID: String, image: UIImage)?

    var body: some View {
        let width = CoverStore.bucket(points: points, scale: scale)
        let image = picture(width: width)
        Rectangle()
            .fill(Color(.secondarySystemBackground))
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                } else {
                    Image(systemName: "film")
                        .font(.system(size: points * 0.14))
                        .foregroundStyle(.quaternary)
                }
            }
            .clipped()
            .task(id: "\(item.id)-\(item.coverRevision ?? "")-\(width)-\(model.isOnline)") {
                guard let loaded = await model.covers.image(for: item, width: width) else { return }
                // Fade only the first appearance; a swap for a sharper size is silent.
                withAnimation(image == nil ? .easeOut(duration: 0.2) : nil) {
                    kept = (item.id, loaded)
                }
            }
    }

    /// The wanted size, else what was last shown for this video, else any
    /// size already in memory: a soft cover beats a grey box.
    private func picture(width: Int) -> UIImage? {
        if let exact = model.covers.cached(item, width: width) { return exact }
        if let kept, kept.itemID == item.id { return kept.image }
        return [640, 1280, 1920].lazy.compactMap { model.covers.cached(item, width: $0) }.first
    }
}

/// The watched line: white on a faint track, never the accent, so it reads
/// as part of the picture.
struct WatchedLine: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3))
                Capsule().fill(.white).frame(width: max(3, geo.size.width * min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 3)
    }
}

// MARK: - Words and rules shared by cards and the hero

extension RemoteItem {
    /// Ready, and in a form this phone can play.
    var canPlayOnPhone: Bool {
        guard state == .ready else { return false }
        if case .play = PlaybackChoice.choose(files: files, decoders: DeviceInfo.decoders) { return true }
        return false
    }

    /// The words for an item the Mac has not finished.
    var statusWords: String {
        if let stage { return RemoteWording.status(stage, progress: progress) }
        switch state {
        case .needsAttention: return RemoteWording.status(.needsAttention)
        case .failed: return RemoteWording.status(.failed)
        case .processing, .ready: return "处理中"
        }
    }
}

extension AppModel {
    /// Where playback would pick up, by the same rule the player uses, so a
    /// card never promises a resume that then starts from the beginning.
    func resumePoint(for item: RemoteItem) -> Double? {
        ResumePolicy.startTime(stored: positions.position(for: item.id), duration: item.duration ?? 0)
    }

    /// "剩 12 分钟" from where playback would pick up; nil without a resume
    /// point.
    func remainingWords(for item: RemoteItem) -> String? {
        guard let from = resumePoint(for: item), let duration = item.duration else { return nil }
        return RemoteWording.remaining(duration - from)
    }

    /// The play button's words: "播放", or "继续播放 · 剩 47 分钟" when
    /// playback picks up partway. Where the line is too long, show
    /// `ViewThatFits { Text(playTitle(for:)); Text("继续播放") }`; VoiceOver
    /// reads "继续播放" as the label and the time left as the value.
    func playTitle(for item: RemoteItem) -> String {
        guard resumePoint(for: item) != nil else { return "播放" }
        guard let left = remainingWords(for: item) else { return "继续播放" }
        return "继续播放 · \(left)"
    }
}

/// Which shelf a card sits on. Decides its grey line and its menu, and names
/// the full list the shelf header opens.
enum ShelfKind: Hashable {
    case continueWatching, processing, recent, pinned
    case tag(String)

    var title: String {
        switch self {
        case .continueWatching: return "继续观看"
        case .processing: return "正在处理"
        case .recent: return "最近添加"
        case .pinned: return "置顶"
        case let .tag(name): return name
        }
    }

    /// Prefix of the zoom source ids of this shelf's cards.
    var sourceKey: String {
        switch self {
        case .continueWatching: return "home.continue"
        case .processing: return "home.processing"
        case .recent: return "home.recent"
        case .pinned: return "home.pinned"
        case let .tag(name): return "home.tag.\(name)"
        }
    }
}

/// Pushes a detail page from code (a menu item cannot be a navigation link).
/// Set by each tab's navigation stack.
struct OpenItemAction {
    let open: @MainActor (ItemRoute) -> Void
    @MainActor func callAsFunction(_ route: ItemRoute) { open(route) }
}

extension EnvironmentValues {
    @Entry var openItem: OpenItemAction? = nil
}

// MARK: - Card

/// A 16:9 picture, the title, and one grey line.
struct ItemCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    let item: RemoteItem
    /// Roughly how wide the card is drawn; picks the cover size to fetch.
    var width: CGFloat = 200
    /// 继续观看 says how much is left instead of where the video is from.
    var showsRemaining = false
    /// The id the detail page zooms out of; nil for a card that pushes nothing.
    var sourceID: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The clear box sets the shape; the picture only fills it.
            Color.clear
                .aspectRatio(Theme.cardAspect, contentMode: .fit)
                .overlay { CoverImage(item: item, points: width) }
                .overlay(alignment: .bottom) { progressLine }
                .clipShape(.rect(cornerRadius: Theme.cardRadius))
                .zoomSource(id: sourceID, in: zoomNamespace)
            VStack(alignment: .leading, spacing: 2) {
                // Two lines are always reserved so a row of cards keeps one height.
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1, reservesSpace: true)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityValue(spokenValue)
    }

    /// Watched share, or the Mac's progress, over a faint dark fade so a
    /// white line shows on a bright cover.
    @ViewBuilder private var progressLine: some View {
        if let fraction = lineFraction {
            WatchedLine(fraction: fraction)
                .padding(8)
                .padding(.top, 14)
                .background {
                    LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
                }
        }
    }

    private var lineFraction: Double? {
        if item.state != .ready {
            guard let stage = item.stage, RemoteWording.isMoving(stage), let p = item.progress, p.isFinite else { return nil }
            return p
        }
        guard let f = model.positions.fraction(for: item.id), f > 0 else { return nil }
        return f
    }

    private var caption: String {
        if item.state != .ready { return item.statusWords }
        if showsRemaining, let left = model.remainingWords(for: item) { return left }
        return RemoteWording.infoLine(item)
    }

    private var spokenValue: String {
        var parts: [String] = []
        if item.state == .ready {
            if model.positions.isWatched(item.id) {
                parts.append("已看完")
            } else if let f = model.positions.fraction(for: item.id), f > 0 {
                parts.append("已看 \(max(1, Int((f * 100).rounded())))%")
            }
        }
        if !caption.isEmpty { parts.append(caption) }
        return parts.joined(separator: "，")
    }
}

private extension View {
    /// Registers the picture as the place the detail page grows out of.
    @ViewBuilder
    func zoomSource(id: String?, in namespace: Namespace.ID?, radius: CGFloat = Theme.cardRadius) -> some View {
        if let id, let namespace {
            matchedTransitionSource(id: id, in: namespace) {
                $0.clipShape(.rect(cornerRadius: radius))
            }
        } else {
            self
        }
    }
}

/// Cards sink a little under the finger.
struct PressableCard: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .opacity(configuration.isPressed && reduceMotion ? 0.7 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// A card that opens its detail page, with the long-press menu every card
/// shares.
struct ItemCardLink: View {
    let item: RemoteItem
    /// Unique per card on screen, e.g. "home.recent.<id>".
    let sourceID: String
    var kind: ShelfKind? = nil
    var width: CGFloat = 200

    @State private var player = PlaybackLauncher()

    private var route: ItemRoute { ItemRoute(itemID: item.id, sourceID: sourceID) }

    var body: some View {
        NavigationLink(value: route) {
            ItemCard(item: item, width: width, showsRemaining: kind == .continueWatching, sourceID: sourceID)
        }
        .buttonStyle(PressableCard())
        .contextMenu { ItemMenu(item: item, route: route, kind: kind, player: player) }
    }
}

/// The long-press menu every video shares, on cards and in list rows.
struct ItemMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openItem) private var openItem
    let item: RemoteItem
    let route: ItemRoute
    var kind: ShelfKind? = nil
    /// Owned by the card or row, so a start outlives the closed menu.
    let player: PlaybackLauncher

    var body: some View {
        // Playing is offered only when it will work, so the menu never
        // needs a place to explain a failure. With a resume point the two
        // ways in are named apart, so nobody guesses where 播放 starts.
        if item.canPlayOnPhone {
            if model.resumePoint(for: item) != nil {
                Button("继续播放", systemImage: "play") {
                    player.play(item, model: model)
                }
                .disabled(!model.isOnline)
                Button("从头播放", systemImage: "arrow.counterclockwise") {
                    player.play(item, model: model, from: 0)
                }
                .disabled(!model.isOnline)
            } else {
                Button("播放", systemImage: "play") {
                    player.play(item, model: model)
                }
                .disabled(!model.isOnline)
            }
        }
        if item.state == .ready {
            if model.positions.isWatched(item.id) {
                Button("标为未看", systemImage: "circle") { model.positions.clear(item.id) }
            } else {
                Button("标为已看", systemImage: "checkmark.circle") { model.positions.markWatched(item.id) }
            }
            if kind == .continueWatching {
                Button("从继续观看中移除", systemImage: "minus.circle") { model.positions.clear(item.id) }
            }
        }
        if let openItem {
            Button("查看详情", systemImage: "info.circle") { openItem(route) }
        }
    }
}

// MARK: - Row

/// One video as a list row: a small 16:9 picture, the title, one grey line.
/// For finding a known video, where a column scans faster than a grid.
struct ItemRowLink: View {
    @Environment(AppModel.self) private var model
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    let item: RemoteItem
    /// Unique per row on screen, e.g. "search.results.<id>".
    let sourceID: String

    @State private var player = PlaybackLauncher()

    private static let thumbWidth: CGFloat = 120
    private static let thumbRadius: CGFloat = 8

    private var route: ItemRoute { ItemRoute(itemID: item.id, sourceID: sourceID) }

    var body: some View {
        NavigationLink(value: route) {
            HStack(spacing: 12) {
                Color.clear
                    .aspectRatio(Theme.cardAspect, contentMode: .fit)
                    .frame(width: Self.thumbWidth)
                    .overlay { CoverImage(item: item, points: Self.thumbWidth) }
                    .overlay(alignment: .bottom) {
                        // The same watched line the cards carry.
                        if item.state == .ready, let f = model.positions.fraction(for: item.id), f > 0 {
                            WatchedLine(fraction: f)
                                .padding(6)
                                .padding(.top, 8)
                                .background {
                                    LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
                                }
                        }
                    }
                    .clipShape(.rect(cornerRadius: Self.thumbRadius))
                    .zoomSource(id: sourceID, in: zoomNamespace, radius: Self.thumbRadius)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .lineLimit(2)
                    let line = item.state == .ready ? RemoteWording.infoLine(item) : item.statusWords
                    if !line.isEmpty {
                        Text(line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .contextMenu { ItemMenu(item: item, route: route, player: player) }
    }
}

// MARK: - Shelf

/// A titled row of cards that snaps card by card. With a `kind`, the title
/// opens the full list, but only when that list shows something the row
/// does not: more videos, or enough of them to want a grid.
struct Shelf: View {
    let title: String
    let items: [RemoteItem]
    /// How many videos the full list holds; nil when it holds just these.
    var total: Int? = nil
    /// Overrides the tab's zoom namespace; leave nil to use the tab's.
    var namespace: Namespace.ID? = nil
    var kind: ShelfKind? = nil
    /// Prefix of the cards' zoom source ids; must differ between shelves on
    /// one page.
    var sourceKey: String? = nil

    @Environment(\.dynamicTypeSize) private var typeSize

    private var key: String { sourceKey ?? kind?.sourceKey ?? "shelf.\(title)" }

    /// The kind to open, when opening it is worth an arrow.
    private var opens: ShelfKind? {
        guard let kind, items.count >= 3 || (total ?? items.count) > items.count else { return nil }
        return kind
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
                .padding(.horizontal, Theme.margin)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: Theme.cardSpacing) {
                    ForEach(items) { item in
                        ItemCardLink(item: item, sourceID: "\(key).\(item.id)", kind: kind, width: 230)
                            // Four sevenths of the row: one card and most of
                            // the next, so the row plainly scrolls. Wider at
                            // the accessibility sizes, so titles keep a line's worth.
                            .containerRelativeFrame(.horizontal, count: 7, span: typeSize.isAccessibilitySize ? 6 : 4, spacing: Theme.cardSpacing)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, Theme.margin, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
        .transformEnvironment(\.itemZoomNamespace) { current in
            if let namespace { current = namespace }
        }
    }

    @ViewBuilder private var header: some View {
        if let kind = opens {
            NavigationLink(value: kind) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.title3.bold())
                        .foregroundStyle(.primary)
                    Image(systemName: "chevron.right")
                        .font(.subheadline.bold())
                        .foregroundStyle(.secondary)
                }
                // A 44 pt target without pushing the rows apart.
                .padding(.vertical, 10)
                .contentShape(.rect)
                .padding(.vertical, -10)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityHint("查看全部")
            .accessibilityAddTraits(.isHeader)
        } else {
            Text(title)
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
        }
    }
}

// MARK: - Grid

/// A run of cards under an optional heading.
struct ItemGroup: Identifiable {
    var title: String?
    var items: [RemoteItem]
    var id: String { title ?? "" }
}

/// Two cards across on a phone; headings only where a group has a title.
struct ItemGrid: View {
    let groups: [ItemGroup]
    /// Prefix of the cards' zoom source ids.
    let sourceKey: String
    var kind: ShelfKind? = nil

    init(items: [RemoteItem], sourceKey: String, kind: ShelfKind? = nil) {
        self.init(groups: [ItemGroup(title: nil, items: items)], sourceKey: sourceKey, kind: kind)
    }

    init(groups: [ItemGroup], sourceKey: String, kind: ShelfKind? = nil) {
        self.groups = groups
        self.sourceKey = sourceKey
        self.kind = kind
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        LazyVGrid(
            // One card across at the accessibility sizes: two narrow
            // columns left a word or two per title line.
            columns: typeSize.isAccessibilitySize
                ? [GridItem(.flexible(), alignment: .top)]
                : [GridItem(.adaptive(minimum: 160), spacing: Theme.cardSpacing, alignment: .top)],
            alignment: .leading,
            spacing: Theme.margin
        ) {
            ForEach(groups) { group in
                Section {
                    ForEach(group.items) { item in
                        ItemCardLink(item: item, sourceID: "\(sourceKey).\(item.id)", kind: kind, width: 190)
                    }
                } header: {
                    if let title = group.title {
                        Text(title)
                            .font(.title3.bold())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
        }
        .padding(.horizontal, Theme.margin)
    }
}
