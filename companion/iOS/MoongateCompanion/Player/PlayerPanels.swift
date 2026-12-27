import MoongateRemoteCore
import SwiftUI
import UIKit

// MARK: - Upright

/// The short bar over the upright picture, as on a sheet: a tap or a swipe
/// down puts the player away. The picture itself carries nothing but the
/// video.
struct CollapseHandle: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Capsule()
                .fill(.white.opacity(0.4))
                .frame(width: 36, height: 5)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("收起")
    }
}

/// Everything under the upright picture: the title, the transcript, and
/// the controls held at the bottom, as Music lays out Now Playing with
/// lyrics. With the transcript off there is no middle: the title sits right
/// over the timeline and `PlayerPage` centres the picture in the room above.
///
/// With the transcript on and the video playing, the controls step aside
/// after a while untouched, and the transcript takes their room, as Music's
/// do over lyrics; scrolling, a tap or the picture's controls bring them
/// back. Not with VoiceOver, which needs them where it found them. Pulled
/// down by the handle, they stay away for reading until it brings them back.
struct PortraitPanel: View {
    @Bindable var controller: PlayerController
    let activity: ControlsActivity
    let fullScreen: FullScreenItem
    /// The buttons on the picture show: a tap there wakes these too.
    let pictureControlsVisible: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var drawer = PlayerDrawer()
    @State private var drawerHeight: CGFloat = 0
    @State private var restTask: Task<Void, Never>?
    @State private var isMenuOpen = false

    /// Untouched this long over the transcript, the controls step aside.
    static let restDelay: Duration = .seconds(5)

    var body: some View {
        let readsAlong = TranscriptPanel.middle(controller) == .transcript
        VStack(spacing: 0) {
            heading
                .padding(.horizontal, Theme.margin)
                .padding(.top, 16)
            if Self.hasMiddle(controller) {
                TranscriptPanel(controller: controller, cover: cover, resting: drawer.position == .resting, wake: wake)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, 10)
                    // It runs on under the controls, so uncovering it moves
                    // no line of it.
                    .padding(.bottom, slidesOver ? -drawerHeight : 0)
                    .transition(.opacity)
            } else {
                Spacer().frame(height: Self.headingGap)
            }
            VStack(spacing: 0) {
                if readsAlong {
                    // Its own slide stops at the screen's edge.
                    Color.clear.frame(height: TranscriptHandle.height)
                }
                controls
                    .offset(y: slide)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { drawerHeight = $0 }
            .overlay(alignment: .top) {
                if readsAlong { handle }
            }
            .frame(height: !slidesOver && drawer.position == .reading ? TranscriptHandle.height : nil, alignment: .top)
        }
        .onAppear { scheduleRest() }
        .onDisappear { restTask?.cancel() }
        .onChange(of: controller.intendsToPlay) { wake() }
        .onChange(of: readsAlong) {
            if !readsAlong { withAnimation(motion) { drawer.reset() } }
            wake()
        }
        .onChange(of: voiceOver) { wake() }
        .onChange(of: pictureControlsVisible) { _, visible in if visible { wake() } }
    }

    // MARK: The drawer

    /// How far the controls go down: until only the handle is left.
    private var travel: CGFloat { max(0, drawerHeight - TranscriptHandle.height) }

    /// Controls, volume and handle move by this one distance and fade by
    /// `drawer.progress`, in the same animation, so none leaves before another.
    private var slide: CGFloat { reduceMotion ? 0 : travel * drawer.progress }

    /// Lines hidden behind the controls would still be read out one by one:
    /// for those who step through the page the transcript ends above them.
    private var slidesOver: Bool { !voiceOver && !switchControl }

    private var cover: TranscriptCover {
        guard slidesOver else { return TranscriptCover() }
        return TranscriptCover(
            most: drawerHeight, least: drawer.position == .resting ? 0 : TranscriptHandle.height, progress: drawer.progress
        )
    }

    private var motion: Animation { reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.4) }

    private var handle: some View {
        let reading = drawer.position == .reading
        let shown = drawer.position != .resting
        return TranscriptHandle(isReading: reading) {
            setReading(!reading)
        } pulled: { pull in
            switch pull {
            case let .moved(distance): drawer.hold(translation: distance, height: travel)
            case let .ended(distance, velocity):
                withAnimation(motion) { drawer.release(translation: distance, velocity: velocity, height: travel) }
                panelActivity.interacted()
            case .cancelled: withAnimation(motion) { drawer.cancelHold() }
            }
        }
        .offset(y: reduceMotion ? (reading ? travel : 0) : travel * drawer.progress)
        // Without movement it is simply there, at the other end. Its fade
        // stays outside this, with the controls'.
        .transaction { if reduceMotion { $0.animation = nil } }
        .shownWithControls(shown)
    }

    private func setReading(_ on: Bool) {
        withAnimation(motion) { drawer.setReading(on) }
        panelActivity.interacted()
    }

    /// Laid out as Music's Now Playing: the timeline, back / play / forward
    /// on their own, the volume, and under it 字幕稿, the sound's output and
    /// 字幕 in the transport's columns, where Music keeps lyrics, AirPlay and
    /// the queue. That row lifts the block off the screen's bottom edge
    /// rather than the volume line sitting on it.
    ///
    /// They stay in the tree while away, below the screen and out of reach,
    /// so one called back half way down turns round where it is. Each piece
    /// fades on its own because of the menu (see `PlayerMenu`).
    private var controls: some View {
        let shown = drawer.showsControls
        let opacity = 1 - drawer.progress
        return VStack(spacing: 0) {
            PlayerScrubber(controller: controller, interacted: panelActivity.interacted)
                .shownWithControls(shown, opacity: opacity)
            TransportRow(controller: controller, interacted: panelActivity.interacted)
                .shownWithControls(shown, opacity: opacity)
                .padding(.top, Self.transportGap)
            // The native control is hosted once by the player page.
            VolumeSlot(visible: shown, opacity: opacity, activity: panelActivity)
                .padding(.top, Self.volumeGap)
            UnderTransportRow {
                TranscriptToggle(controller: controller)
                    .shownWithControls(shown, opacity: opacity)
            } center: {
                AudioRouteButton(isShown: shown, opacity: opacity, interacted: panelActivity.interacted)
            } trailing: {
                SubtitleMenu(controller: controller, look: .bare, activity: panelActivity, isShown: shown, opacity: opacity)
            }
            .padding(.top, Self.bottomRowGap)
        }
        .padding(.horizontal, Theme.margin)
        .padding(.bottom, Self.bottomInset)
    }

    /// Two groups, as Music has them: the timeline with the transport
    /// close under it, then the volume with the row under it, the wider gap
    /// between the two.
    static let transportGap: CGFloat = 6
    static let volumeGap: CGFloat = 20
    static let bottomRowGap: CGFloat = 8
    /// Above the home indicator, as Music leaves under its bottom row.
    static let bottomInset: CGFloat = 22

    /// The page's, and this panel's own waking.
    private var panelActivity: ControlsActivity {
        ControlsActivity(
            interacted: {
                activity.interacted()
                wake()
            },
            menu: { open in
                activity.menu(open)
                isMenuOpen = open
                // Opening one shows them too; they stay while it is open.
                wake()
            }
        )
    }

    private var canRest: Bool {
        controller.isTranscriptShown && controller.intendsToPlay && controller.scrubTime == nil
            && !voiceOver && !isMenuOpen && !drawer.isHeld
    }

    private func wake() {
        if drawer.position == .resting {
            withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.35)) { drawer.wake() }
        }
        scheduleRest()
    }

    private func scheduleRest() {
        restTask?.cancel()
        guard canRest else { return }
        restTask = Task {
            try? await Task.sleep(for: Self.restDelay)
            guard !Task.isCancelled, canRest else { return }
            // Slowly, so it reads as making room rather than a change.
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.6)) { drawer.rest() }
        }
    }

    /// One line of title, the site under it, and "…" beside them, as Music
    /// sets the song over the controls. Two lines at the largest text
    /// sizes, where one held only the first few words.
    private var heading: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.item.title)
                    .font(.headline)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                if let notice = controller.stream?.message, !notice.isEmpty {
                    Text(notice).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                } else if let site = controller.item.site {
                    Text(site)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // At the largest sizes the transcript keeps the room, not the title.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            MoreMenu(controller: controller, fullScreen: fullScreen, activity: panelActivity)
        }
    }

    static func hasMiddle(_ controller: PlayerController) -> Bool {
        TranscriptPanel.middle(controller) != nil
    }

    /// Between the title and the timeline when there is no middle.
    static let headingGap: CGFloat = 24

}

/// The inner screen keeps the transport within reach while reading.
struct WidePlayerControls: View {
    let controller: PlayerController
    let activity: ControlsActivity

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.item.title).font(.headline).lineLimit(1)
                    if let notice = controller.stream?.message, !notice.isEmpty {
                        Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                VolumeSlot(activity: activity).frame(width: 140)
                AudioRouteButton(interacted: activity.interacted)
                MoreMenu(controller: controller, fullScreen: FullScreenItem(isOn: false, isOffered: false) {}, activity: activity)
            }
            PlayerScrubber(controller: controller, interacted: activity.interacted)
            HStack {
                TranscriptToggle(controller: controller)
                TransportRow(controller: controller, interacted: activity.interacted)
                SubtitleMenu(controller: controller, look: .bare, activity: activity)
            }
            .frame(maxWidth: 520)
        }
        .padding(.horizontal, Theme.margin)
        .padding(.bottom, 8)
    }
}

/// The grabber on top of the controls, as on a sheet: pulled down or tapped
/// it puts them away and leaves the page to the transcript; at the bottom
/// it brings them back.
private struct TranscriptHandle: View {
    enum Pull {
        case moved(CGFloat)
        case ended(CGFloat, velocity: CGFloat)
        case cancelled
    }

    let isReading: Bool
    let toggle: () -> Void
    let pulled: (Pull) -> Void

    static let height: CGFloat = 32
    /// Reaches a little over the transcript's faded edge, for a 44 pt target.
    private static let reach: CGFloat = 12
    /// Clear of both screen edges, where the system's own swipes begin.
    private static let width: CGFloat = 120

    var body: some View {
        Capsule()
            .fill(.white.opacity(0.4))
            .frame(width: 36, height: 5)
            .frame(width: Self.width, height: Self.height)
            .padding(.top, Self.reach)
            .contentShape(.rect)
            // A tap, not a Button: that one also fires at the end of a short
            // pull that never left it.
            .onTapGesture(perform: toggle)
            .gesture(HandlePull(pulled: pulled))
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, toggle)
            .accessibilityLabel(isReading ? "收起全文" : "展开全文")
            .padding(.top, -Self.reach)
    }
}

/// Up and down on the handle only. There it goes before the cover's own
/// swipe down; everywhere else that swipe, the scrolling and the edge swipe
/// never meet it.
private struct HandlePull: UIGestureRecognizerRepresentable {
    let pulled: (TranscriptHandle.Pull) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var lastMove: TimeInterval = 0

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view?.window)
            return abs(velocity.y) > abs(velocity.x)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy other: UIGestureRecognizer
        ) -> Bool {
            other is UIPanGestureRecognizer && !(other is UIScreenEdgePanGestureRecognizer)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        // In the window: the handle itself moves under the finger.
        let distance = pan.translation(in: pan.view?.window).y
        switch pan.state {
        case .began, .changed:
            context.coordinator.lastMove = ProcessInfo.processInfo.systemUptime
            pulled(.moved(distance))
        case .ended:
            // A finger that stopped sends nothing more, and the recognizer
            // still tells the speed it had: held still, that is no flick.
            let stopped = ProcessInfo.processInfo.systemUptime - context.coordinator.lastMove > 0.1
            pulled(.ended(distance, velocity: stopped ? 0 : pan.velocity(in: pan.view?.window).y))
        case .cancelled, .failed: pulled(.cancelled)
        default: break
        }
    }
}

/// How much of the transcript's lower end the controls lie over.
struct TranscriptCover: Equatable {
    /// With the controls up. The playing line is placed for this at all
    /// times, so it does not move when they go.
    var most: CGFloat = 0
    var least: CGFloat = 0
    /// 0 with the controls up … 1 with them away.
    var progress: Double = 0

    var now: CGFloat { most + (least - most) * progress }
}

/// The same transcript and retry states below or beside the picture.
struct TranscriptPanel: View {
    let controller: PlayerController
    var cover = TranscriptCover()
    var resting = false
    var wake: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    fileprivate enum Middle: Hashable { case transcript, loading, failed }

    fileprivate static func middle(_ controller: PlayerController) -> Middle? {
        if controller.isTranscriptShown, controller.transcript != nil { return .transcript }
        if controller.showsTranscript, controller.isLoadingSubtitles { return .loading }
        if controller.showsTranscript, controller.subtitlesFailed { return .failed }
        return nil
    }

    private var shownMiddle: Middle? { Self.middle(controller) }

    /// One gives way to the other softly, blurred through, rather than
    /// cutting.
    var body: some View {
        ZStack {
            middleContent
                .id(shownMiddle)
                .transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.4), value: shownMiddle)
    }

    @ViewBuilder private var middleContent: some View {
        if controller.isTranscriptShown, let edition = controller.transcript {
            TranscriptView(controller: controller, edition: edition, cover: cover, controlsResting: resting, interacted: wake)
        } else if controller.showsTranscript, controller.isLoadingSubtitles {
            ProgressView()
                .tint(.white)
                .accessibilityLabel("正在读取字幕")
                .padding(.bottom, cover.now)
        } else if controller.showsTranscript, controller.subtitlesFailed {
            VStack(spacing: 14) {
                Text("字幕没读出来")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.85))
                Button("重试") { controller.retrySubtitles() }
                    .buttonStyle(.glass)
                    .controlSize(.large)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, cover.now)
        }
    }
}

/// Highlight the cue that has actually started. Browsing lifts the dimming
/// on the other lines and suspends follow until a seek or a return, asked
/// for or by itself once idle. What may move when is `TranscriptFollow`'s.
private struct TranscriptView: View {
    let controller: PlayerController
    let edition: TranscriptPresentation
    private var subtitles: RemoteSubtitles { edition.subtitles }
    private var isCurrentEdition: Bool { controller.transcript?.id == edition.id }
    var cover = TranscriptCover()
    var controlsResting = false
    var interacted: () -> Void = {}
    @Environment(PlayerReading.self) private var reading
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @State private var follow = TranscriptFollow()
    @State private var entered = false
    /// The last word from a row on whether it can be read where it is. A
    /// playing cue whose row has said nothing is not on screen.
    @State private var seen: Seen?

    private struct Seen: Equatable {
        let index: Int
        let readable: Bool
    }

    /// Everything a return by itself waits for: any change starts the wait
    /// over.
    private struct Idle: Equatable {
        let turn: Int
        let may: Bool
    }

    // Keep the current row's measurement even when browsing takes it off
    // screen. A cached lazy row may reappear without a size change.
    @State private var heights: [Int: CGFloat] = [:]
    @State private var returnInset: CGFloat = 52

    private enum Edge { case start }
    private var normalTop: CGFloat { typeSize.isAccessibilitySize ? 20 : 44 }

    private struct Target: Equatable {
        let index: Int
        let height: CGFloat
        let top: CGFloat
        let viewport: CGFloat
        let following: Bool
    }

    /// Leave time to read even when dialogue is short or playback sped up.
    /// One clock drives both the focus transfer and the scroll, with no
    /// queued animation for the next cue.
    private var followDuration: Double {
        guard isCurrentEdition, let index = controller.transcriptIndex, subtitles.cues.indices.contains(index) else { return 0.48 }
        let cues = subtitles.cues
        let end = index + 1 < cues.count ? cues[index + 1].start : cues[index].end
        let interval = (end - cues[index].start) / max(0.5, Double(controller.rate))
        return min(0.48, max(0.10, interval * 0.60))
    }

    var body: some View {
        GeometryReader { viewport in
            transcript(in: viewport.size)
        }
    }

    private func transcript(in viewport: CGSize) -> some View {
        let active = isCurrentEdition ? controller.transcriptIndex : nil
        let index = active ?? 0
        let height = heights[index] ?? 0
        // Placed for the room above the controls even while they are away.
        let room = max(0, viewport.height - cover.most - height)
        let top = min(normalTop, max(0, room - 6))
        let bottom = min(40, room - top + 4)
        let target = Target(index: index, height: height, top: top, viewport: viewport.height, following: follow.isFollowing)
        let duration = followDuration
        // The lines dim for reading along only once the way back is over.
        let readsAlong = follow.isFollowing && !follow.isReturning
        let currentVisible = seen?.index == index && seen?.readable == true
        let visibleBottom = viewport.height - (cover.progress < 1 ? cover.most : cover.least)
        let idle = Idle(turn: follow.turn, may: follow.mayReturnAlone(
            currentVisible: currentVisible, isPlaying: controller.isPlaying && controller.scrubTime == nil,
            hasReadingFocus: voiceOver || switchControl || reading.page != nil
        ))
        let laneInset: CGFloat = viewport.width >= 390
            && controller.subtitleSize != .large && typeSize <= .large ? 12 : 0
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(subtitles.cues.indices, id: \.self) { index in
                        let row = edition.row(at: index)
                        let lane = row?.lane ?? .unassigned
                        let isActive = index == (active ?? 0)
                        TranscriptLine(
                            lines: row.map { controller.transcriptLines(for: $0.cue, in: edition) } ?? [],
                            onRight: lane == .second,
                            inset: lane == .unassigned ? 0 : laneInset,
                            focus: .init(index: index, active: active, following: readsAlong && !voiceOver),
                            duration: duration,
                            size: controller.subtitleSize
                        ) {
                            // A row from a replaced track may still be transitioning out.
                            guard isCurrentEdition, let row else { return }
                            // A tap where the transport used to be only wakes it.
                            if controlsResting {
                                interacted()
                                return
                            }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            interacted()
                            withAnimation(.easeOut(duration: 0.18)) { follow.returnToCurrent() }
                            controller.seek(to: row.cue.start + 0.01)
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            guard isCurrentEdition else { return }
                            heights[index] = height
                        }
                        // Only the playing row reports, and only as it
                        // comes into reach or leaves it.
                        .onGeometryChange(for: Seen?.self) { row in
                            guard isActive else { return nil }
                            let frame = row.frame(in: .scrollView(axis: .vertical))
                            return Seen(index: index, readable: TranscriptFollow.isReadable(
                                top: frame.minY, bottom: frame.maxY, visibleTop: 0, visibleBottom: visibleBottom
                            ))
                        } action: { if let next = $0 { seen = next } }
                        .onDisappear {
                            if seen?.index == index { seen = nil }
                            if isCurrentEdition, index != (controller.transcriptIndex ?? 0) { heights[index] = nil }
                        }
                        .offset(y: entered || reduceMotion ? 0 : 14)
                        .opacity(entered || reduceMotion ? 1 : 0)
                        .animation(
                            reduceMotion ? nil : .smooth(duration: 0.34)
                                .delay(Double(min(max(index - (active ?? 0), 0), 4)) * 0.035),
                            value: entered
                        )
                        .id(index)
                    }
                }
                // Even the shortest first and last cues can reach the same anchor.
                .padding(.top, normalTop)
                .padding(.bottom, max(returnInset + 16, viewport.height - normalTop - 44))
                .id(Edge.start)
            }
            .contentMargins(.horizontal, Theme.margin, for: .scrollContent)
            .scrollIndicators(.hidden)
            .mask {
                // The previous group already fades as a unit. A second top fade
                // would darken the active line when the controls step aside.
                let offers = follow.offersReturn(currentVisible: currentVisible)
                let edges = EdgeFades(top: follow.isFollowing ? 0 : 16, bottom: follow.isFollowing ? bottom : 16)
                    .padding(.bottom, offers ? returnInset : 0)
                if reduceMotion {
                    // Nothing slides: what the controls uncover fades in.
                    ZStack {
                        edges.padding(.bottom, cover.most)
                        edges.padding(.bottom, cover.least).opacity(cover.progress)
                    }
                } else {
                    edges.padding(.bottom, cover.now)
                }
            }
            // Lines behind the controls take no touch meant for those.
            .contentShape(Uncovered(bottom: cover.now))
            .onScrollPhaseChange { _, phase in
                switch phase {
                case .tracking: follow.touchBegan(browses: false)
                case .interacting:
                    interacted()
                    withAnimation(.easeOut(duration: 0.18)) { follow.touchBegan() }
                case .decelerating: break
                case .idle, .animating: follow.touchSettled()
                @unknown default: follow.touchSettled()
                }
            }
            .onChange(of: target, initial: true) { previous, current in
                align(proxy, current, duration: follow.scrollDuration(
                    cues: current.index - previous.index, cueDuration: duration, reduceMotion: reduceMotion
                ))
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { before, after in
                // A collapsing viewport can finish resizing after the parent layout.
                guard after < before, target.height + normalTop + 6 > after - cover.most else { return }
                align(proxy, target, in: after)
            }
            .onChange(of: controller.subtitleSize) { align(proxy, target) }
            .onChange(of: controller.transcriptMode) { align(proxy, target) }
            .onChange(of: typeSize) { align(proxy, target) }
            .onAppear { entered = true }
            .task(id: follow.turn) {
                guard follow.isReturning else { return }
                let turn = follow.turn
                let wait = reduceMotion ? 0.1 : TranscriptFollow.returnDuration + 0.05
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.18)) { follow.landed(turn) }
            }
            .task(id: idle) {
                guard idle.may else { return }
                try? await Task.sleep(for: .seconds(TranscriptFollow.idleDelay))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.18)) { follow.returnToCurrent() }
            }
            .overlay(alignment: .bottom) {
                if follow.offersReturn(currentVisible: currentVisible) {
                    Button("回到当前句") {
                        withAnimation(.easeOut(duration: 0.18)) { follow.returnToCurrent() }
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.glass)
                    .padding(.vertical, 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { returnInset = $0 }
                    .padding(.bottom, cover.now)
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.18), value: follow.offersReturn(currentVisible: currentVisible))
        }
    }

    private func align(_ proxy: ScrollViewProxy, _ target: Target, in container: CGFloat? = nil, duration: Double? = nil) {
        guard isCurrentEdition, target.following, !subtitles.cues.isEmpty else { return }
        let viewport = container ?? target.viewport
        // A row that has not been on screen has no height yet. It gets one
        // on the way, and the scroll bends to it.
        let height = target.height > 0 ? target.height : 60
        let top = min(normalTop, max(0, viewport - cover.most - height - 6))
        withAnimation(duration.map { .smooth(duration: $0) }) {
            if target.index == 0 && top == normalTop {
                // The origin includes the breathing room above the first row.
                proxy.scrollTo(Edge.start, anchor: .top)
            } else {
                // Matching fractional points on the row and viewport places
                // the top at a fixed distance, including variable-height cues.
                let room = viewport - height
                proxy.scrollTo(target.index, anchor: UnitPoint(x: 0.5, y: room > 0 ? top / room : 0))
            }
        }
    }
}

/// Everything above the controls.
private struct Uncovered: Shape {
    let bottom: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(0, rect.height - bottom)))
    }
}

private struct TranscriptLine: View {
    enum Focus: Equatable {
        case current, past, next, distant, reading

        init(index: Int, active: Int?, following: Bool) {
            if index == active { self = .current }
            else if !following { self = .reading }
            else if index == (active ?? -1) + 1 { self = .next }
            else if let active, index < active { self = .past }
            else { self = .distant }
        }

        func brightness(increasedContrast: Bool) -> Double {
            switch self {
            case .current: 1
            case .reading: 0.75
            case .past: 0
            case .next: increasedContrast ? 0.68 : 0.52
            case .distant: increasedContrast ? 0.68 : 0.36
            }
        }
    }

    let lines: [ShownLine]
    let onRight: Bool
    let inset: CGFloat
    let focus: Focus
    let duration: Double
    let size: SubtitleSize
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize

    private func font(for role: SubtitleLine.Role) -> Font {
        switch size {
        case .small: role == .main ? .body.bold() : .footnote.weight(.medium)
        case .standard: role == .main ? .title2.bold() : .body.weight(.medium)
        case .large: role == .main ? .title.bold() : .title3.weight(.medium)
        }
    }

    var body: some View {
        let current = focus == .current
        let emphasize = current || focus == .reading || typeSize.isAccessibilitySize || reduceMotion
        let soften = focus == .distant && !emphasize && !reduceTransparency && contrast != .increased
        let brightness = focus.brightness(increasedContrast: contrast == .increased || typeSize.isAccessibilitySize)
        // Fade both languages together before the upper edge can separate them.
        let fade = focus == .past ? min(0.15, duration * 0.4) : min(0.21, duration * 0.65)
        Button(action: action) {
            // Always measure at the active size. Scaling the complete bilingual
            // block keeps wrapping and row height constant through every handoff.
            VStack(alignment: onRight ? .trailing : .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.text)
                        .typesettingLanguage(line.language ?? Locale.Language(identifier: "und"), isEnabled: line.language != nil)
                        .font(font(for: line.role))
                        .foregroundStyle(Color.white.opacity(line.role == .main ? 1 : 0.8))
                        .multilineTextAlignment(onRight ? .trailing : .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: onRight ? .trailing : .leading)
                }
            }
            .padding(onRight ? .leading : .trailing, inset)
            .scaleEffect(emphasize ? 1 : 0.92, anchor: onRight ? .trailing : .leading)
            .animation(reduceMotion ? nil : .smooth(duration: min(0.36, duration)), value: focus)
            // The new line comes into focus before the scroll settles.
            .blur(radius: soften ? 0.65 : 0)
            .opacity(brightness)
            .animation(reduceMotion ? nil : .easeOut(duration: fade), value: focus)
            .padding(.vertical, 4)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .allowsHitTesting(focus != .past)
        .accessibilityHint("从这句开始播放")
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

/// Soft top and bottom edges for a list that scrolls under the title and
/// above the controls: fixed heights, so a line dissolves before it meets them.
private struct EdgeFades: View {
    let top: CGFloat
    let bottom: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: top)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: bottom)
        }
    }
}

// MARK: - Sideways

/// Over the full-screen picture after a tap: 收起 top left, 字幕 and "…" top
/// right, the transport in the middle and the timeline at the bottom, over a
/// light dim, inside the safe area.
struct LandscapeControls: View {
    @Bindable var controller: PlayerController
    let visible: Bool
    let activity: ControlsActivity
    let close: () -> Void
    let fullScreen: FullScreenItem
    let reportTop: (CGFloat) -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var panel: RoundedRectangle { RoundedRectangle(cornerRadius: 26, style: .continuous) }

    var body: some View {
        // Each piece fades on its own: the menus are UIKit buttons, which
        // must not sit under a view that is faded or made untouchable.
        ZStack {
            // The glass is clear over the picture; the dim keeps it and the
            // white symbols readable on a bright frame.
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .opacity(visible ? 1 : 0)
            VStack(spacing: 0) {
                // No GlassEffectContainer: it draws the glass itself and
                // leaves it up while each circle fades with the controls.
                HStack(spacing: 12) {
                    CollapseButton(action: close)
                        .shownWithControls(visible)
                    Spacer()
                    VolumeSlot(visible: visible, activity: activity).frame(width: 154)
                    SubtitleMenu(controller: controller, look: .glass, activity: activity, isShown: visible)
                    MoreMenu(controller: controller, fullScreen: fullScreen, activity: activity, isShown: visible)
                }
                Spacer(minLength: 0)
                TransportRow(controller: controller, sideways: true, interacted: activity.interacted)
                    // The failure message takes the middle of the screen.
                    .shownWithControls(visible && controller.failure == nil)
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.item.title)
                        .font(.headline)
                        .lineLimit(1)
                        // Over the picture it stays a caption, not a banner.
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .accessibilityAddTraits(.isHeader)
                    if let notice = controller.stream?.message, !notice.isEmpty {
                        Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    PlayerScrubber(controller: controller, interacted: activity.interacted)
                }
                // The title and the timeline on one glass panel, as the TV
                // app sets them over the picture.
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 6)
                .background { if reduceTransparency { panel.fill(Color(white: 0.16)) } }
                .glassEffect(reduceTransparency ? .identity : .regular, in: panel)
                .shownWithControls(visible)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { reportTop($0) }
            }
            .padding(.horizontal, 8)
            .padding(.top, 12)
        }
    }
}
