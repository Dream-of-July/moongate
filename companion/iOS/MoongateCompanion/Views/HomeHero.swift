import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit
import Vision

/// The home page's featured videos, one page each, swiped sideways. Each
/// page is the video's picture from the top of the screen down to about six
/// tenths of it, cropped around what the eye goes to, with the title, one
/// grey line, Play and "…" on its lower part where it runs into the page.
/// On a home network the page in front plays its video silently for a
/// while, then the next page comes; once someone swipes or taps the dots,
/// the pages stay where they are put (`HeroPreviewPolicy`).
struct HeroCarousel: View {
    let items: [RemoteItem]

    @Environment(\.screenTopInset) private var topInset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The strips the system keeps at the sides: the words stay clear of them.
    @Environment(\.screenSideInsets) private var sides
    @Environment(\.screenHeight) private var screenHeight
    @State private var current: String?
    /// Swiped or stepped this visit: the pages no longer turn by themselves.
    @State private var touched = false
    /// Half the pictures are on screen, not scrolled away up the page.
    @State private var isVisible = true

    /// How much of the screen's height the picture takes.
    static let share: CGFloat = 0.55

    /// The featured picture's height on a screen this tall.
    static func height(screen: CGFloat) -> CGFloat {
        // Before the root has measured the window: about a phone's.
        ((screen > 0 ? screen : 880) * share).rounded()
    }
    /// Room under the buttons for the page dots, and under the dots.
    private static let dotsGap: CGFloat = 18
    private static let dotSize: CGFloat = 7
    private static let below: CGFloat = 20

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(items) { item in
                    HeroPage(
                        item: item,
                        topInset: topInset,
                        sides: sides,
                        bottomSpace: Self.dotsGap + Self.dotSize + Self.below,
                        isInFront: isVisible && item.id == (current ?? items.first?.id),
                        finished: { advance(from: item.id) }
                    )
                    .containerRelativeFrame(.horizontal)
                    .id(item.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { touched = true }
        }
        .onScrollVisibilityChange(threshold: 0.5) { isVisible = $0 }
        .scrollIndicators(.hidden)
        // A pull-down stretches the picture above the page.
        .scrollClipDisabled(sides.leading == 0 && sides.trailing == 0)
        // Edge to edge, also under a side strip the system keeps (the
        // folded iPhone's): the next page starts past the screen's edge.
        .ignoresSafeArea(edges: .horizontal)
        // From the whole screen, so the picture keeps its height when the
        // bar of a playing video comes and goes under it.
        .frame(height: Self.height(screen: screenHeight))
        .overlay(alignment: .bottom) {
            if items.count > 1 {
                PageDots(count: items.count, current: index, size: Self.dotSize) {
                    touched = true
                    step($0)
                }
                    .padding(.bottom, Self.below)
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

    /// The page in front is done (its video played, or it rested): the next
    /// one, after the last the first, unless the pages should stay.
    private func advance(from id: String) {
        guard id == (current ?? items.first?.id),
              HeroPreviewPolicy.advances(
                  touched: touched, reducesMotion: reduceMotion, voiceOver: UIAccessibility.isVoiceOverRunning,
                  isPlayingSomething: PlayerPresenter.shared.isPlayingSomething, pages: items.count
              ) else { return }
        let next = (index + 1) % items.count
        withAnimation(.smooth(duration: 0.8)) { current = items[next].id }
    }

    private func step(_ by: Int) {
        let next = min(max(index + by, 0), items.count - 1)
        withAnimation(reduceMotion ? nil : .default) { current = items[next].id }
    }
}

/// One featured video. The words sit at the bottom of the page, so Play is
/// at one height on every page, title lines or not.
private struct HeroPage: View {
    @Environment(AppModel.self) private var model
    @Environment(ItemOpener.self) private var opener: ItemOpener?
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    let item: RemoteItem
    /// Where the status bar ends: the words never go above it.
    let topInset: CGFloat
    let sides: EdgeInsets
    let bottomSpace: CGFloat
    /// The page in front, with its picture on screen.
    let isInFront: Bool
    /// Its video played, or it rested on its picture: time for the next.
    let finished: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var player = PlaybackLauncher()
    @State private var preview = HeroPreviewPlayer()
    /// Play's height, which grows with the text size; "…" matches it.
    @State private var capsuleHeight = ControlMetrics.height
    /// How tall the title, the line and the buttons are: the shade under
    /// them starts above them.
    @State private var wordsHeight: CGFloat = 200
    /// The picture and where the eye goes in it; nil until both are known,
    /// so it never shows the middle first and jumps sideways.
    @State private var shown: (image: UIImage, focus: UnitPoint)?

    /// A frame of the video, large enough to fill the page on any phone.
    private static let width = 1920

    private var sourceID: String { "home.hero.\(item.id)" }
    private var canStart: Bool { model.canPlay(item) && !player.isStarting }

    var body: some View {
        details
            // The page has a fixed height: past this the title and Play
            // would outgrow it, so they stop here, as Apple TV's do.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wordsHeight = $0 }
            .padding(.leading, Theme.margin + sides.leading)
            .padding(.trailing, Theme.margin + sides.trailing)
            .padding(.top, topInset + 96)
            .padding(.bottom, bottomSpace)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .background { picture }
            // Wide on the sides only: a pull-down shows more picture above.
            .mask { Rectangle().padding(.top, -2000) }
            .task(id: "\(item.id)-\(item.coverRevision ?? "")-\(model.isOnline)") {
                await load()
            }
            .task(id: previewConditions) { await runPreview() }
            .onDisappear { preview.stop() }
    }

    // MARK: Moving preview

    private var previewConditions: HeroPreviewPolicy.Conditions {
        let route = model.route
        return HeroPreviewPolicy.Conditions(
            isCurrentPage: isInFront,
            isOnline: model.isOnline,
            // Straight to the Mac, on Wi-Fi or inside this network (the Mac on
            // the phone's hotspot): never mobile data or a relay.
            isOnLocalNetwork: model.isOnLan || route?.kind == .direct
                && (NetworkCost.shared.isUnmetered || HeroPreviewPolicy.isLocalAddress(route?.remote ?? "")),
            canPlay: item.canPlayOnPhone,
            isLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            reducesMotion: reduceMotion,
            isPlayingSomething: PlayerPresenter.shared.isPlayingSomething,
            isActive: scenePhase == .active
        )
    }

    /// Rests on the picture, plays the video silently for a while and fades
    /// back; or, when it may not move, rests a little longer. Then says so.
    /// A change of any condition cancels it and starts again.
    private func runPreview() async {
        let conditions = previewConditions
        guard conditions.isCurrentPage else {
            preview.stop()
            return
        }
        // Music from another app keeps playing: a silent video would still
        // take the sound away from it.
        let plays = HeroPreviewPolicy.plays(conditions) && !AVAudioSession.sharedInstance().isOtherAudioPlaying
        if plays, case let .play(file, _) = PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders) {
            guard await rest(HeroPreviewPolicy.delay) else { return }
            do {
                try await model.bridge.start()
            } catch {
                PlaybackLog.note("预览：桥没有开始监听 \(error)")
                return
            }
            let from = HeroPreviewPolicy.startTime(resume: model.resumePoint(for: item), duration: item.duration ?? 0)
            preview.start(url: model.bridge.url(for: file), at: from)
            guard await rest(HeroPreviewPolicy.length) else { return }
            preview.settle()
            guard await rest(0.8) else { return }
            preview.stop()
        } else {
            preview.stop()
            guard await rest(HeroPreviewPolicy.stillDwell) else { return }
        }
        finished()
    }

    /// Waits; false when the wait was cut short.
    private func rest(_ seconds: Double) async -> Bool {
        do {
            try await Task.sleep(for: .seconds(seconds))
            return true
        } catch {
            return false
        }
    }

    // MARK: Picture

    /// The picture, filling the page. Tapping it plays, like Play on it.
    private var picture: some View {
        Button(action: play) {
            Color.black
                .overlay {
                    if let shown {
                        FocusedFill(image: shown.image, focus: shown.focus)
                            .transition(.opacity)
                    }
                }
                .overlay { HeroPreviewLayer(preview: preview, focus: shown?.focus ?? .center) }
                .clipped()
                .overlay { HeroShade(topInset: topInset, wordsTop: wordsHeight + bottomSpace) }
        }
        .buttonStyle(HeroPress())
        .zoomSource(id: sourceID, in: zoomNamespace, radius: 0)
        .disabled(!canStart)
        // Play says the same; VoiceOver meets it once.
        .accessibilityHidden(true)
        // Pulled down at the top of the page, the picture grows upward
        // instead of leaving a gap.
        .visualEffect { content, proxy in
            let pull = max(proxy.frame(in: .scrollView(axis: .vertical)).minY, 0)
            return content.scaleEffect(1 + pull / max(proxy.size.height, 1), anchor: .bottom)
        }
    }

    /// The large frame, and where its subject is. Without a picture the
    /// page stays black under the words.
    private func load() async {
        guard let key = CoverFocus.key(item) else { return }
        if let image = model.covers.exact(item, width: Self.width),
           let focus = CoverFocus.shared.cached(key, image) {
            shown = (image, focus)
            return
        }
        guard let image = await model.covers.image(for: item, width: Self.width) else { return }
        let focus = await CoverFocus.shared.focus(key, of: image)
        withAnimation(.easeOut(duration: 0.25)) { shown = (image, focus) }
    }

    // MARK: Words and buttons

    private var details: some View {
        VStack(spacing: 0) {
            title
            // The length: how far along it is, the Play capsule shows.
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
                } else if !model.canPlay(item) {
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
            if let opener {
                ItemActionButtons(item: item) { opener.action = $0 }
            }
            WatchedButtons(item: item)
            LinkButtons(item: item)
            if let opener { RemoveFromMacButton(item: item) { opener.action = $0 } }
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

// MARK: - Shade

/// Over the picture: a little dark at the top so the clock and the buttons
/// there read, and from just above the words down into the page's black,
/// so white words read on any picture. Darker when the person asked for
/// more contrast or less see-through.
private struct HeroShade: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let topInset: CGFloat
    /// From the bottom of the page to the top of the words.
    let wordsTop: CGFloat

    var body: some View {
        let strong = reduceTransparency || contrast == .increased
        GeometryReader { geo in
            let height = max(geo.size.height, 1)
            let at = { (y: CGFloat) in min(max(y / height, 0), 1) }
            ZStack {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(strong ? 0.6 : 0.4), location: 0),
                        .init(color: .clear, location: at(topInset + 90)),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: at(height - wordsTop - 110)),
                        .init(color: .black.opacity(strong ? 0.8 : 0.6), location: at(height - wordsTop + 20)),
                        .init(color: .black.opacity(strong ? 0.92 : 0.85), location: at(height - 60)),
                        .init(color: .black, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Focus

/// Where the eye goes in each featured cover, worked out once per cover by
/// the system's attention finder, so a tall crop of a wide picture keeps the
/// people in it rather than the middle of the frame.
@MainActor
final class CoverFocus {
    static let shared = CoverFocus()
    private var done: [String: UnitPoint] = [:]
    private var working: [String: Task<UnitPoint, Never>] = [:]

    /// The cover as the Mac last changed it; nil without a cover.
    static func key(_ item: RemoteItem) -> String? {
        item.coverRevision.map { "\(item.id)-\($0)" }
    }

    /// Per cover and size: a smaller size the Mac sends is the website's
    /// picture, not the frame.
    func cached(_ key: String, _ image: UIImage) -> UnitPoint? { done[Self.sized(key, image)] }

    private static func sized(_ key: String, _ image: UIImage) -> String { "\(key)-\(Int(image.size.width))" }

    func focus(_ key: String, of image: UIImage) async -> UnitPoint {
        let key = Self.sized(key, image)
        if let known = done[key] { return known }
        if let task = working[key] { return await task.value }
        let picture = image.cgImage
        let task = Task.detached(priority: .userInitiated) { await CoverFocus.find(in: picture) }
        working[key] = task
        let found = await task.value
        working[key] = nil
        done[key] = found
        return found
    }

    /// The middle of everything the finder picks out; the picture's middle
    /// when it finds nothing.
    nonisolated private static func find(in picture: CGImage?) async -> UnitPoint {
        guard let picture,
              let seen = try? await GenerateAttentionBasedSaliencyImageRequest().perform(on: picture)
        else { return .center }
        let boxes = seen.salientObjects.map(\.boundingBox.cgRect)
        guard let first = boxes.first else { return .center }
        let all = boxes.dropFirst().reduce(first) { $0.union($1) }
        // Vision counts up from the bottom.
        return UnitPoint(x: all.midX, y: 1 - all.midY)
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
