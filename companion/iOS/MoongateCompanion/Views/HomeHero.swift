import CoreImage
import CoreImage.CIFilterBuiltins
import MoongateRemoteCore
import SwiftUI
import UIKit

/// The home page's featured videos, one page each, swiped sideways. Each
/// page shows its cover whole at the top, just under the status bar, the
/// same picture blurred and enlarged below it fading into the page, and the
/// title, one grey line, Play and "…" centred on the blur. About two thirds
/// of the screen on a phone. No auto-advance.
struct HeroCarousel: View {
    let items: [RemoteItem]

    @Environment(\.screenTopInset) private var topInset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var current: String?

    /// Room under the buttons for the page dots, then the fade into the page.
    private static let dotsGap: CGFloat = 20
    private static let dotSize: CGFloat = 7
    static let fade: CGFloat = 56

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(items) { item in
                    HeroPage(
                        item: item,
                        topInset: topInset,
                        bottomSpace: Self.dotsGap + Self.dotSize + Self.fade
                    )
                    .containerRelativeFrame(.horizontal)
                    .id(item.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .scrollIndicators(.hidden)
        // The blur reaches above the first page for a pull-down.
        .scrollClipDisabled()
        .overlay(alignment: .bottom) {
            if items.count > 1 {
                PageDots(count: items.count, current: index, size: Self.dotSize) { step($0) }
                    .padding(.bottom, Self.fade)
            }
        }
        .onChange(of: items.map(\.id)) { _, ids in
            // A video that left the library takes its page with it.
            if let current, !ids.contains(current) { self.current = ids.first }
        }
    }

    private var index: Int {
        guard let current else { return 0 }
        return items.firstIndex { $0.id == current } ?? 0
    }

    private func step(_ by: Int) {
        let next = min(max(index + by, 0), items.count - 1)
        withAnimation(reduceMotion ? nil : .default) { current = items[next].id }
    }
}

/// One featured video. Every page is the same height, title lines or not,
/// so Play sits at one height on all of them.
private struct HeroPage: View {
    @Environment(AppModel.self) private var model
    @Environment(ItemOpener.self) private var opener: ItemOpener?
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    let item: RemoteItem
    /// Where the status bar ends: the picture starts there, its blurred
    /// reflection reaches up behind the status bar.
    let topInset: CGFloat
    let bottomSpace: CGFloat

    @State private var player = PlaybackLauncher()
    /// Play's height, which grows with the text size; "…" matches it.
    @State private var capsuleHeight = ControlMetrics.height

    private var sourceID: String { "home.hero.\(item.id)" }
    private var canStart: Bool { model.isOnline && !player.isStarting }

    var body: some View {
        VStack(spacing: 0) {
            picture
            details
                .padding(.horizontal, Theme.margin)
                .padding(.top, 16)
        }
        .padding(.top, topInset)
        .padding(.bottom, bottomSpace)
        .frame(maxWidth: .infinity, alignment: .top)
        .background(alignment: .top) {
            HeroBackdrop(item: item, pictureTop: topInset, fade: HeroCarousel.fade)
        }
    }

    // MARK: Picture

    /// The cover, whole. Tapping it plays, like Play below it.
    private var picture: some View {
        Button(action: play) {
            Color.clear
                .aspectRatio(Theme.cardAspect, contentMode: .fit)
                .overlay { CoverImage(item: item, points: 400) }
                .clipped()
                // The lower edge runs into the blur instead of ending on a line.
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.78),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                }
        }
        .buttonStyle(HeroPress())
        .zoomSource(id: sourceID, in: zoomNamespace, radius: 0)
        .disabled(!canStart)
        // Play below says the same; VoiceOver meets it once.
        .accessibilityHidden(true)
    }

    // MARK: Words and buttons

    private var details: some View {
        VStack(spacing: 0) {
            title
            let info = RemoteWording.infoLine(item)
            // A blank line still takes its place, so Play stays put.
            Text(info.isEmpty ? " " : info)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.top, 6)
            buttons
                .padding(.top, 18)
            // Why Play is grey, in Play's own place: nothing covers the
            // picture to say it.
            Group {
                if let note = player.message {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if !model.isOnline {
                    OfflineLine()
                }
            }
            .multilineTextAlignment(.center)
            .padding(.top, 12)
        }
        .frame(maxWidth: .infinity)
    }

    /// Up to two lines, always two lines tall and set at the bottom, so a
    /// short title moves away from the picture, not the buttons.
    private var title: some View {
        ZStack(alignment: .bottom) {
            Text(verbatim: "A\nA")
                .hidden()
                .accessibilityHidden(true)
            Text(item.title)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
        }
        .font(.title.bold())
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var buttons: some View {
        // Side by side; one above the other only when the text is so large
        // that they no longer fit.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { capsule; more }
            VStack(spacing: 12) { capsule; more }
        }
    }

    private var capsule: some View {
        PlayCapsule(item: item, model: model, isStarting: player.isStarting, action: play)
            .disabled(!canStart)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { capsuleHeight = $0 }
    }

    private var more: some View {
        Menu {
            if item.canPlayOnPhone, model.resumePoint(for: item) != nil {
                Section {
                    Button("从头播放", systemImage: "arrow.counterclockwise") {
                        player.play(item, model: model, from: 0)
                    }
                    .disabled(!canStart)
                }
            }
            Section {
                Button("信息", systemImage: "info.circle") {
                    opener?.showInfo(item, from: sourceID)
                }
            }
            WatchedButtons(item: item)
        } label: {
            GlassCircle(diameter: max(ControlMetrics.height, capsuleHeight)) {
                Label("更多", systemImage: "ellipsis")
            }
        }
        // The circle is the whole look: no tint, no second background.
        .menuStyle(.button)
        .buttonStyle(.plain)
    }

    private func play() {
        player.play(item, model: model)
    }
}

/// A picture that dims a little under the finger; a full-width picture that
/// shrank would pull away from the screen's edges.
private struct HeroPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

// MARK: - Backdrop

/// The cover blurred, enlarged and darkened, from behind the status bar down
/// to the bottom of the page, where it fades into the page. Right above the
/// sharp picture, behind the status bar, sits the picture's own top edge
/// mirrored and blurred, so it carries on without a seam. It all reaches
/// above the page too, so a pull-down shows more of it rather than a gap.
private struct HeroBackdrop: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let item: RemoteItem
    /// Where the sharp picture starts on the page.
    let pictureTop: CGFloat
    /// How tall the fade into the page is.
    let fade: CGFloat

    @State private var backdrop: BlurredCover?

    /// How far it reaches above the page.
    private static let reach: CGFloat = 400

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let pictureHeight = size.width / Theme.cardAspect
            ZStack(alignment: .top) {
                if let image = backdrop?.image {
                    let still = reduceMotion
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .saturation(1.2)
                        // Moves slower than the page while swiping: depth,
                        // not motion, and none with Reduce Motion.
                        .visualEffect { content, proxy in
                            content.offset(x: still ? 0 : -proxy.frame(in: .scrollView(axis: .horizontal)).minX * 0.3)
                        }
                        .transition(.opacity)
                }
                shade(height: size.height, width: size.width)
                reflection(width: size.width, height: pictureHeight)
                    .offset(y: Self.reach + pictureTop - pictureHeight)
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .mask {
                // Into the page's own black, over the last stretch.
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: max(0, 1 - fade / max(size.height, 1))),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
        }
        .padding(.top, -Self.reach)
        .accessibilityHidden(true)
        .task(id: "\(item.id)-\(item.coverRevision ?? "")-\(model.isOnline)") {
            await load()
        }
    }

    private var strong: Bool { reduceTransparency || contrast == .increased }

    /// The picture flipped upside down and blurred, its lower edge on the
    /// picture's top edge: what shows behind the status bar. Dimmed so the
    /// clock reads, more on a bright cover; it fades out upward into the blur.
    private func reflection(width: CGFloat, height: CGFloat) -> some View {
        Color.clear
            .frame(width: width, height: height)
            .overlay { CoverImage(item: item, points: 400) }
            .clipped()
            .scaleEffect(x: 1, y: -1)
            .blur(radius: 14, opaque: true)
            .overlay(Color.black.opacity(Self.darkness(strong ? 0.55 : 0.32, over: backdrop?.top, keep: 0.45)))
            .mask {
                LinearGradient(colors: [.clear, .black, .black], startPoint: .top, endPoint: .bottom)
            }
    }

    /// Darker toward the bottom, where the words sit; darker still on a
    /// bright cover, and when the person asked for more contrast or less
    /// see-through.
    private func shade(height: CGFloat, width: CGFloat) -> some View {
        let top = Self.reach + pictureTop
        let pictureBottom = top + width / Theme.cardAspect
        // What the title sits on: dark enough that white words stay clear.
        let base = strong ? 0.66 : 0.45
        let lift = Self.darkness(base, over: backdrop?.words, keep: 0.22) - base
        func at(_ y: CGFloat) -> CGFloat { min(max(y / max(height, 1), 0), 1) }
        func black(_ opacity: Double) -> Color { .black.opacity(min(opacity + lift, 0.92)) }
        return LinearGradient(
            stops: [
                .init(color: .black.opacity(strong ? 0.6 : 0.35), location: 0),
                .init(color: .black.opacity(strong ? 0.6 : 0.35), location: at(top)),
                .init(color: black(strong ? 0.62 : 0.4), location: at(pictureBottom)),
                .init(color: black(strong ? 0.78 : 0.58), location: at(pictureBottom + 170)),
                .init(color: black(strong ? 0.85 : 0.7), location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        )
    }

    /// How dark a black layer over a picture this bright (0 black, 1 white)
    /// must be so that what shows through stays at `keep` or darker; never
    /// less than `base`.
    private static func darkness(_ base: Double, over brightness: CGFloat?, keep: CGFloat) -> Double {
        guard let brightness, brightness > keep else { return base }
        return max(base, Double(1 - keep / brightness))
    }

    private func load() async {
        guard let key = BackdropStore.key(item) else { return }
        if let done = BackdropStore.shared.cached(key) {
            backdrop = done
            return
        }
        // Any size of the cover will do: the blur keeps nothing finer.
        let source: UIImage?
        if let cached = model.covers.cached(item, width: 640) {
            source = cached
        } else {
            source = await model.covers.image(for: item, width: 640)
        }
        guard let source, let made = await BackdropStore.shared.make(key, from: source) else { return }
        withAnimation(.easeOut(duration: 0.25)) { backdrop = made }
    }
}

/// A featured cover made small and soft, and how bright it is where words
/// and the clock sit over it.
final class BlurredCover: Sendable {
    let image: UIImage
    /// 0 black to 1 white: the middle of the lower part, behind the title
    /// and the buttons.
    let words: CGFloat
    /// The top edge, which shows mirrored behind the clock.
    let top: CGFloat

    init(image: UIImage, words: CGFloat, top: CGFloat) {
        self.image = image
        self.words = words
        self.top = top
    }
}

/// Blurred stand-ins for the featured covers, made once per cover and kept,
/// so the page never blurs a full-size picture while it scrolls.
@MainActor
final class BackdropStore {
    static let shared = BackdropStore()
    private let done = NSCache<NSString, BlurredCover>()
    private var working: [String: Task<BlurredCover?, Never>] = [:]

    /// The cover as the Mac last changed it; nil without a cover.
    static func key(_ item: RemoteItem) -> String? {
        item.coverRevision.map { "\(item.id)-\($0)" }
    }

    func cached(_ key: String) -> BlurredCover? {
        done.object(forKey: key as NSString)
    }

    func make(_ key: String, from source: UIImage) async -> BlurredCover? {
        if let backdrop = cached(key) { return backdrop }
        if let task = working[key] { return await task.value }
        let task = Task.detached(priority: .userInitiated) { BackdropStore.blur(source) }
        working[key] = task
        let backdrop = await task.value
        working[key] = nil
        if let backdrop { done.setObject(backdrop, forKey: key as NSString) }
        return backdrop
    }

    nonisolated private static let context = CIContext(options: [.cacheIntermediates: false])

    /// A small, soft copy: 96 pixels across is plenty once blurred, and it
    /// draws for nothing at any size.
    nonisolated static func blur(_ source: UIImage) -> BlurredCover? {
        guard let cgImage = source.cgImage, cgImage.width > 0 else { return nil }
        let input = CIImage(cgImage: cgImage)
        let shrink = CIFilter.lanczosScaleTransform()
        shrink.inputImage = input
        shrink.scale = Float(96 / input.extent.width)
        shrink.aspectRatio = 1
        guard let small = shrink.outputImage else { return nil }
        let area = small.extent
        let blurred = small.clampedToExtent()
            .applyingGaussianBlur(sigma: 5)
            .cropped(to: area)
        guard let output = context.createCGImage(blurred, from: area) else { return nil }
        // Core Image counts up from the bottom. Filled into the tall page,
        // the picture shows only its middle; the words sit over its lower
        // part, the clock over its top edge.
        let words = CGRect(x: area.minX + area.width * 0.35, y: area.minY + area.height * 0.05,
                           width: area.width * 0.3, height: area.height * 0.3)
        let top = CGRect(x: area.minX, y: area.minY + area.height * 0.85,
                         width: area.width, height: area.height * 0.15)
        return BlurredCover(
            image: UIImage(cgImage: output),
            words: brightness(of: blurred, in: words),
            top: brightness(of: blurred, in: top)
        )
    }

    /// The average brightness of one part of a picture, 0 black to 1 white;
    /// 0 when it cannot tell, which leaves the shade as it is.
    nonisolated private static func brightness(of image: CIImage, in rect: CGRect) -> CGFloat {
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = rect
        // One pixel, placed where the part starts.
        guard let output = average.outputImage, !output.extent.isInfinite else { return 0 }
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(output, toBitmap: &pixel, rowBytes: 4,
                       bounds: CGRect(origin: output.extent.origin, size: CGSize(width: 1, height: 1)),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        // Weighted as the eye weighs the three colours: near enough to judge
        // white words on it.
        return (0.2126 * CGFloat(pixel[0]) + 0.7152 * CGFloat(pixel[1]) + 0.0722 * CGFloat(pixel[2])) / 255
    }
}

// MARK: - Page dots

/// Small dots under the buttons: which featured video this is. For
/// VoiceOver they are one control that swipes up and down through them.
private struct PageDots: View {
    let count: Int
    let current: Int
    let size: CGFloat
    let step: (Int) -> Void

    var body: some View {
        HStack(spacing: size) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(.white.opacity(index == current ? 1 : 0.35))
                    .frame(width: size, height: size)
            }
        }
        .animation(.easeOut(duration: 0.2), value: current)
        .accessibilityElement()
        .accessibilityLabel("第 \(current + 1) 页，共 \(count) 页")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1)
            case .decrement: step(-1)
            @unknown default: break
            }
        }
    }
}
