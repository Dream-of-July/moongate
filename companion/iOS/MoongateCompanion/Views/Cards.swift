import MoongateRemoteCore
import SwiftUI
import UIKit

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
                } else if item.isStream {
                    VStack(spacing: 7) {
                        Image(systemName: "play.rectangle")
                            .font(.system(size: min(32, points * 0.14)))
                        Text(item.sourceURL?.host()?.replacingOccurrences(of: "www.", with: "") ?? "在线")
                            .font(.caption2).lineLimit(1).truncationMode(.middle)
                    }
                    .padding(.horizontal, 8)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                } else {
                    Image(systemName: "film")
                        .font(.system(size: points * 0.14))
                        .foregroundStyle(.quaternary)
                }
            }
            .clipped()
            .task(id: "\(item.id)-\(item.coverRevision ?? "")-\(width)-\(model.isOnline)") {
                guard !item.isStream, let loaded = await model.covers.image(for: item, width: width) else { return }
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

/// A picture filling its box without stretching, cut so that `focus` stays
/// as near the middle as the picture's edges allow.
struct FocusedFill: View {
    let image: UIImage
    let focus: UnitPoint

    var body: some View {
        GeometryReader { geo in
            let box = geo.size
            let aspect = image.size.width / max(image.size.height, 1)
            let width = max(box.width, box.height * aspect)
            let height = width / max(aspect, 0.01)
            let left = min(max(focus.x * width - box.width / 2, 0), width - box.width)
            let top = min(max(focus.y * height - box.height / 2, 0), height - box.height)
            Image(uiImage: image)
                .resizable()
                .frame(width: width, height: height)
                .offset(x: -left, y: -top)
        }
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
    /// Ready, or still being worked on with a whole video already there
    /// (the Mac offers no file while it downloads), in a form this phone
    /// can play. Subtitles being made do not stop the video.
    var isStream: Bool { id.hasPrefix("stream:") }

    var canPlayOnPhone: Bool {
        if isStream { return true }
        guard state == .ready || state == .processing else { return false }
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
        ResumePolicy.startTime(stored: history(for: item).position(for: item.id), duration: item.duration ?? 0)
    }

    /// "剩 12 分钟" from where playback would pick up; nil without a resume
    /// point. Read aloud only: on screen, progress is a fill or a line.
    func remainingWords(for item: RemoteItem) -> String? {
        guard let from = resumePoint(for: item), let duration = item.duration else { return nil }
        return RemoteWording.remaining(duration - from)
    }

    /// The same, short enough for the foot of a card's picture.
    func remainingShortWords(for item: RemoteItem) -> String? {
        guard let from = resumePoint(for: item), let duration = item.duration else { return nil }
        return RemoteWording.remainingShort(duration - from)
    }
}

/// Which shelf a card sits on. Decides its grey line and its menu, and names
/// the full list the shelf's 全部 opens.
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

// MARK: - Tapping a video

/// The video whose info sheet is up, and the card it was opened from, so the
/// sheet grows out of that card.
struct InfoTarget: Identifiable, Hashable {
    let itemID: String
    /// The zoom source on screen; nil to open without the zoom.
    let sourceID: String?
    var id: String { itemID }
}

/// What tapping a video does on the browse pages: it plays at once when it
/// plays on this phone, and otherwise opens its info. One per tab; the tab's
/// stack shows the info sheet and says why a start could not happen, so a
/// tap is never silent.
@MainActor
@Observable
final class ItemOpener {
    /// Shared by every card on the tab, so a start outlives a closed menu.
    let player = PlaybackLauncher()
    /// The info sheet on screen.
    var info: InfoTarget?
    /// Why the video just tapped did not start.
    var problem: String?
    var renaming: RemoteItem?
    var editedTitle = ""
    /// 存到手机 or 重新处理, picked in a card's menu.
    var action: ItemAction?

    func open(_ item: RemoteItem, from sourceID: String?, model: AppModel) {
        if item.canPlayOnPhone {
            play(item, model: model)
        } else {
            showInfo(item, from: sourceID)
        }
    }

    func play(_ item: RemoteItem, model: AppModel, from start: Double? = nil) {
        // The video streams from the Mac: without it the player would only
        // open onto an error.
        guard model.canPlay(item) else {
            problem = model.link == .connecting ? "正在连接 Mac…" : model.offlineTitle
            return
        }
        player.play(item, model: model, from: start)
        if let message = player.message { problem = message }
    }

    func showInfo(_ item: RemoteItem, from sourceID: String?) {
        info = InfoTarget(itemID: item.id, sourceID: sourceID)
    }
}

// MARK: - Card

/// The same card on every shelf and in every grid, as Apple TV's: a 16:9
/// picture whose foot says where the video stands (`CardStrip`), and the
/// title under it on up to two lines (always reserved, so a row lines up).
/// At the largest text sizes, three, and not reserved: a grid is one column
/// then, so there is no row to line up.
struct ItemCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    @Environment(\.dynamicTypeSize) private var typeSize
    let item: RemoteItem
    /// Roughly how wide the card is drawn; picks the cover size to fetch.
    var width: CGFloat = 200
    /// The id the info sheet zooms out of; nil for a card that opens nothing.
    var sourceID: String? = nil
    /// Room kept at the end of the title for the card's "…".
    var titleTrailing: CGFloat = 0
    /// On 继续观看: where it was left, at the foot of the picture.
    var showsProgress = false

    var body: some View {
        VStack(alignment: .leading, spacing: Self.titleGap) {
            // The clear box sets the shape; the picture only fills it.
            Color.clear
                .aspectRatio(Theme.cardAspect, contentMode: .fit)
                .overlay { CoverImage(item: item, points: width) }
                .overlay(alignment: .bottom) { CardStrip(item: item, showsProgress: showsProgress) }
                .overlay(alignment: .topTrailing) { ProcessingBadge(item: item) }
                .clipShape(.rect(cornerRadius: Theme.cardRadius))
                .zoomSource(id: sourceID, in: zoomNamespace)
            Text(item.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 2, reservesSpace: !typeSize.isAccessibilitySize)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: typeSize.isAccessibilitySize)
                .padding(.trailing, titleTrailing)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityValue(spokenValue)
    }

    static let titleGap: CGFloat = 8

    /// Everything the picture and the old grey line said, for VoiceOver:
    /// the screen keeps it short, the voice need not.
    private var spokenValue: String {
        var parts: [String] = []
        if item.state == .ready {
            if model.history(for: item).isWatched(item.id) {
                parts.append("已看完")
            } else if let f = model.history(for: item).fraction(for: item.id), f > 0 {
                parts.append("已看 \(max(1, Int((f * 100).rounded())))%")
                if let left = model.remainingWords(for: item) { parts.append(left) }
            }
        }
        let caption = item.state == .ready ? RemoteWording.infoLine(item) : item.statusWords
        if !caption.isEmpty { parts.append(caption) }
        return parts.joined(separator: "，")
    }
}

/// The foot of a card's picture, only where it says something. On
/// 继续观看, as on Apple TV: a small Play, the watched line and the time
/// left. While the Mac works on a video, how far it has got (the ring at
/// the top shows the share). Anywhere else nothing: the picture and the
/// title are enough, and the length is on the video's page.
struct CardStrip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    let item: RemoteItem
    var showsProgress = false

    var body: some View {
        if item.state != .ready {
            strip {
                Spacer(minLength: 0)
                words(item.statusWords)
            }
        } else if showsProgress, let fraction, let left = model.remainingShortWords(for: item) {
            strip {
                Image(systemName: "play.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                WatchedLine(fraction: fraction)
                words(left)
            }
        }
    }

    private func strip<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .padding(.top, 20)
            .background {
                // Enough dark under the white for a bright cover, no more.
                LinearGradient(
                    colors: [.clear, .black.opacity(contrast == .increased ? 0.8 : 0.55)],
                    startPoint: .top, endPoint: .bottom
                )
            }
            // The card says it all to VoiceOver.
            .accessibilityHidden(true)
    }

    private func words(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
    }

    /// The share watched when Play would pick up part way: the same rule
    /// as the time left beside it, so the two always agree.
    private var fraction: Double? {
        guard let f = model.watchedFraction(for: item), f > 0 else { return nil }
        return f
    }
}

extension View {
    /// Registers the picture as the place the info sheet grows out of.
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

/// A card that plays its video when tapped (or opens its info when it cannot
/// play here), with the long-press menu every card shares, and the same
/// menu one tap away behind the "…" at the end of its title.
struct ItemCardButton: View {
    @Environment(AppModel.self) private var model
    @Environment(ItemOpener.self) private var opener: ItemOpener?
    let item: RemoteItem
    /// Unique per card on screen, e.g. "home.recent.<id>".
    let sourceID: String
    var kind: ShelfKind? = nil
    var width: CGFloat = 200
    /// How wide the card is laid out, for where its title starts.
    @State private var drawnWidth: CGFloat = 0

    var body: some View {
        Button {
            opener?.open(item, from: sourceID, model: model)
        } label: {
            ItemCard(
                item: item, width: width, sourceID: sourceID,
                titleTrailing: Self.menuWidth - Self.menuOverhang, showsProgress: kind == .continueWatching
            )
        }
        .buttonStyle(PressableCard())
        .contextMenu { ItemMenu(item: item, sourceID: sourceID, kind: kind) }
        .accessibilityHint(item.canPlayOnPhone ? "播放" : "查看信息")
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { drawnWidth = $0 }
        // On the card, not in it: a press on "…" opens the menu and leaves
        // the card still. Its middle sits on the title's first line.
        .overlay(alignment: .topTrailing) {
            if drawnWidth > 0 {
                Menu {
                    ItemMenu(item: item, sourceID: sourceID, kind: kind)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: Self.menuWidth, height: Self.menuHeight)
                        .contentShape(.rect)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .accessibilityLabel("更多")
                .padding(.top, drawnWidth / Theme.cardAspect + ItemCard.titleGap + firstLineMiddle - Self.menuHeight / 2)
                // The dots end where the picture does.
                .padding(.trailing, -Self.menuOverhang)
            }
        }
    }

    /// The smallest target a finger finds, as the HIG asks.
    private static let menuWidth: CGFloat = 44
    private static let menuHeight: CGFloat = 44
    /// How far the target reaches past the card's edge, so the dots line up with it.
    private static let menuOverhang: CGFloat = 12
    /// Half the title's first line, growing with the text size.
    @ScaledMetric(relativeTo: .subheadline) private var firstLineMiddle: CGFloat = 10
}

/// How far the Mac has got with a video, as a small ring at its picture's
/// top right, apart from the watched line at the foot. Drawn like the rings
/// in 正在处理: white on a faint track, a spinner while the share is
/// unknown, "!" in orange when it needs the person and in red when it
/// failed, a pause symbol when paused; nothing once ready.
struct ProcessingBadge: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem
    var diameter: CGFloat = 26
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Copying to this phone: the same ring, with an arrow down in it so it
    /// is never read as the Mac's work.
    private var copying: Double? {
        guard model.saver.itemID == item.id, model.saver.isCopying else { return nil }
        return model.saver.fraction ?? 0
    }

    var body: some View {
        if item.state != .ready || copying != nil {
            ring
                .frame(width: diameter * 0.6, height: diameter * 0.6)
                .frame(width: diameter, height: diameter)
                .background {
                    if reduceTransparency { Circle().fill(Color(white: 0.15)) }
                }
                .glassEffect(reduceTransparency ? .identity : .regular.tint(.black.opacity(0.3)), in: .circle)
                .padding(diameter * 0.3)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: share)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var ring: some View {
        let line = max(2, diameter * 0.09)
        if let copying, item.state == .ready {
            ZStack {
                Circle().stroke(.white.opacity(contrast == .increased ? 0.3 : 0.16), lineWidth: line)
                Circle()
                    .trim(from: 0, to: copying)
                    .stroke(.white, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "arrow.down")
                    .font(.system(size: diameter * 0.3, weight: .bold))
                    .foregroundStyle(.white)
            }
        } else if share == nil, moving {
            ProgressView()
                .controlSize(.mini)
                .tint(.white)
        } else {
            ZStack {
                // Faint, so the share done stands out from it: a brighter
                // track at this size read as a ring nearly full.
                Circle().stroke(.white.opacity(contrast == .increased ? 0.3 : 0.16), lineWidth: line)
                Circle()
                    .trim(from: 0, to: share ?? 0)
                    .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if let glyph {
                    Image(systemName: glyph)
                        .font(.system(size: diameter * 0.3, weight: .bold))
                        .foregroundStyle(tint)
                }
            }
        }
    }

    private var stage: RemoteStage? { item.stage }
    private var moving: Bool { stage.map(RemoteWording.isMoving) ?? (item.state == .processing) }
    private var failed: Bool { item.state == .failed || stage == .failed }
    private var needsPerson: Bool { item.state == .needsAttention || stage == .needsAttention }

    /// The share done, while it means something.
    private var share: Double? {
        guard !failed, let p = item.progress, p.isFinite else { return nil }
        return min(max(p, 0), 1)
    }

    private var tint: Color {
        if failed { return .red }
        if needsPerson { return .orange }
        return .white
    }

    private var glyph: String? {
        if failed || needsPerson { return "exclamationmark" }
        if stage == .paused { return "pause.fill" }
        return nil
    }
}

/// The long-press menu every video shares, on cards and in list rows: how
/// to start it, its info, and marking it watched.
struct ItemMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(ItemOpener.self) private var opener: ItemOpener?
    let item: RemoteItem
    /// The card the info sheet grows out of.
    var sourceID: String? = nil
    var kind: ShelfKind? = nil

    var body: some View {
        if let opener {
            // Playing is offered only when it will work, so the menu never
            // needs a place to explain a failure. With a resume point the two
            // ways in are named apart, so nobody guesses where 播放 starts.
            if item.canPlayOnPhone {
                Section {
                    if model.resumePoint(for: item) != nil {
                        Button("继续播放", systemImage: "play.fill") {
                            opener.play(item, model: model)
                        }
                        Button("从头播放", systemImage: "arrow.counterclockwise") {
                            opener.play(item, model: model, from: 0)
                        }
                    } else {
                        Button("播放", systemImage: "play.fill") {
                            opener.play(item, model: model)
                        }
                    }
                }
                .disabled(!model.canPlay(item))
            }
            Section {
                Button("信息", systemImage: "info.circle") {
                    opener.showInfo(item, from: sourceID)
                }
            }
            ItemActionButtons(item: item) { opener.action = $0 }
        }
        WatchedButtons(item: item, kind: kind)
        LinkButtons(item: item)
        if let opener { RemoveFromMacButton(item: item) { opener.action = $0 } }
        if item.isStream {
            Button("重命名", systemImage: "pencil") {
                opener?.editedTitle = item.title
                opener?.renaming = item
            }
            Button("从资料库移除链接", systemImage: "trash", role: .destructive) {
                do {
                    try model.streams.remove(item.id)
                    PlayerPresenter.shared.removedStream(item.id)
                    model.history(for: item).clear(item.id)
                } catch { opener?.problem = "未能移除链接，请检查储存空间" }
            }
        }
    }
}

/// Marking a video watched or not, and taking it off 继续观看 from there.
/// The web page the video came from: copied, or shared. Nothing for a
/// video imported on the Mac.
struct LinkButtons: View {
    let item: RemoteItem

    var body: some View {
        if let url = item.sourceURL {
            Section {
                Button("拷贝链接", systemImage: "link") { UIPasteboard.general.url = url }
                ShareLink(item: url) { Label("分享链接…", systemImage: "square.and.arrow.up") }
            }
        }
    }
}

struct WatchedButtons: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem
    var kind: ShelfKind? = nil

    var body: some View {
        if item.state == .ready || kind == .continueWatching {
            Section {
                if item.state == .ready {
                    if model.history(for: item).isWatched(item.id) {
                        Button("标为未看", systemImage: "circle") { model.history(for: item).clear(item.id) }
                    } else {
                        Button("标为已看", systemImage: "checkmark.circle") { model.history(for: item).markWatched(item.id) }
                    }
                }
                if kind == .continueWatching {
                    Button("从继续观看中移除", systemImage: "minus.circle") {
                        model.history(for: item).dismissFromContinueWatching(item.id)
                    }
                }
            }
        }
    }
}

// MARK: - Row

/// One video as a list row: a small 16:9 picture, the title, one grey line.
/// For finding a known video, where a column scans faster than a grid.
/// Tapping it does what tapping a card does.
struct ItemRow: View {
    @Environment(AppModel.self) private var model
    @Environment(ItemOpener.self) private var opener: ItemOpener?
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    @Environment(\.dynamicTypeSize) private var typeSize
    let item: RemoteItem
    /// Unique per row on screen, e.g. "search.results.<id>".
    let sourceID: String

    private static let thumbWidth: CGFloat = 120
    /// A card's corners once the picture is card-sized.
    private var radius: CGFloat { typeSize.isAccessibilitySize ? Theme.cardRadius : 8 }

    var body: some View {
        HStack(alignment: typeSize.isAccessibilitySize ? .top : .center, spacing: 8) {
            openButton
            if let opener { infoButton(opener) }
        }
    }

    private var openButton: some View {
        Button {
            opener?.open(item, from: sourceID, model: model)
        } label: {
            // At the largest text sizes the words go under the picture, so
            // they get the whole width.
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                Color.clear
                    .aspectRatio(Theme.cardAspect, contentMode: .fit)
                    .frame(width: typeSize.isAccessibilitySize ? nil : Self.thumbWidth)
                    .overlay { CoverImage(item: item, points: typeSize.isAccessibilitySize ? 400 : Self.thumbWidth) }
                    .overlay(alignment: .topTrailing) {
                        ProcessingBadge(item: item, diameter: typeSize.isAccessibilitySize ? 26 : 20)
                    }
                    .clipShape(.rect(cornerRadius: radius))
                    .zoomSource(id: sourceID, in: zoomNamespace, radius: radius)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .foregroundStyle(.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                    // Where it was left is 继续观看's to show; a result says what it is.
                    let line = item.state == .ready ? RemoteWording.infoLine(item) : item.statusWords
                    if !line.isEmpty {
                        Text(line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        // In a List, keep the primary action from capturing the sibling Info target.
        .buttonStyle(.plain)
        .contextMenu { ItemMenu(item: item, sourceID: sourceID) }
        .accessibilityHint(item.canPlayOnPhone ? "播放" : "查看信息")
    }

    private func infoButton(_ opener: ItemOpener) -> some View {
        Button {
            opener.showInfo(item, from: sourceID)
        } label: {
            Image(systemName: "info.circle")
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(minWidth: ControlMetrics.height, minHeight: ControlMetrics.height)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("信息：\(item.title)")
        .accessibilityIdentifier("\(sourceID).info")
    }
}

// MARK: - Shelf

/// A titled row of cards that snaps card by card. With a `kind`, a trailing
/// 全部 opens the full list, but only when that list shows something the
/// row does not: more videos, or enough of them to want a grid.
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
    /// The row's width, edge to edge.
    @Environment(\.screenSideInsets) private var sideInsets
    @State private var rowWidth: CGFloat = 0

    private var key: String { sourceKey ?? kind?.sourceKey ?? "shelf.\(title)" }

    /// The kind to open, when opening it is worth a 全部.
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
                        ItemCardButton(item: item, sourceID: "\(key).\(item.id)", kind: kind, width: 230)
                            .frame(width: Self.cardWidth(in: rowWidth - 2 * Theme.margin, large: typeSize.isAccessibilitySize))
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, Theme.margin, for: .scrollContent)
            .contentMargins(.trailing, Theme.margin + sideInsets.trailing, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
        .transformEnvironment(\.itemZoomNamespace) { current in
            if let namespace { current = namespace }
        }
    }

    /// On a phone, four sevenths of the row: one card and most of the next,
    /// so the row plainly scrolls; wider at the accessibility sizes, so
    /// titles keep a line's worth. On a wide screen (the unfolded iPhone),
    /// as many cards of about the phone's size as fit, and half of the next.
    static func cardWidth(in length: CGFloat, large: Bool) -> CGFloat {
        let spacing = Theme.cardSpacing
        // Before the row is measured: a phone's card.
        guard length > 0 else { return 200 }
        guard length >= 600 else {
            let span: CGFloat = large ? 6 : 4
            return (length - 6 * spacing) / 7 * span + (span - 1) * spacing
        }
        let target: CGFloat = large ? 340 : 230
        let shown = max(2, ((length + spacing) / (target + spacing)).rounded(.down))
        return (length - shown * spacing) / (shown + 0.5)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            // Well under the featured title, so the page has one main thing.
            Text(title)
                .font(.title3.bold())
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let kind = opens {
                NavigationLink(value: kind) {
                    Text("全部")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        // A 44 pt target without pushing the rows apart.
                        .padding(.vertical, 12)
                        .padding(.horizontal, 10)
                        .contentShape(.rect)
                        .padding(.vertical, -12)
                        .padding(.horizontal, -10)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("全部\(title)")
            }
        }
    }
}

// MARK: - Grid

/// Two cards across on a phone, one at the accessibility sizes.
struct ItemGrid: View {
    let items: [RemoteItem]
    /// Prefix of the cards' zoom source ids.
    let sourceKey: String
    var kind: ShelfKind? = nil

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
            ForEach(items) { item in
                ItemCardButton(item: item, sourceID: "\(sourceKey).\(item.id)", kind: kind, width: 190)
            }
        }
        .padding(.horizontal, Theme.margin)
    }
}
