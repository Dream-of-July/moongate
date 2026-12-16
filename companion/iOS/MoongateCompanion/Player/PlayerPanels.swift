import MoongateRemoteCore
import SwiftUI
import UIKit

// MARK: - Upright

/// 收起 in the picture's top-left corner and "…" in its top-right, the same
/// clear glass circle, over a short shade that keeps them readable on a
/// bright picture. Always there upright, like the controls under the
/// picture; only the sideways controls come and go with a tap.
struct PortraitCorners: View {
    let controller: PlayerController
    let visible: Bool
    let activity: ControlsActivity
    let close: () -> Void
    let fullScreen: FullScreenItem

    var body: some View {
        // Each piece fades on its own: the "…" menu is a UIKit button, which
        // must not sit under a view that is faded or made untouchable.
        ZStack(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.4), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 84)
                .allowsHitTesting(false)
                .opacity(visible ? 1 : 0)
            HStack {
                CollapseButton(action: close)
                    .shownWithControls(visible)
                Spacer()
                MoreMenu(controller: controller, fullScreen: fullScreen, activity: activity, isShown: visible)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// Everything under the upright picture: the title, the transcript (or what
/// to watch next), and the controls held at the bottom, as Music lays out
/// Now Playing with lyrics.
struct PortraitPanel: View {
    @Bindable var controller: PlayerController
    let launcher: PlaybackLauncher
    let activity: ControlsActivity

    var body: some View {
        VStack(spacing: 0) {
            heading
                .padding(.horizontal, Theme.margin)
                .padding(.top, 16)
            middle
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, 10)
            VStack(spacing: 6) {
                PlayerScrubber(controller: controller, interacted: activity.interacted)
                TransportRow(controller: controller, interacted: activity.interacted)
                HStack {
                    SubtitleMenu(controller: controller, look: .bare, activity: activity)
                    Spacer()
                    TranscriptToggle(controller: controller)
                }
                // The symbols line up with the ends of the timeline.
                .padding(.horizontal, -11)
            }
            .padding(.horizontal, Theme.margin)
            .padding(.bottom, 4)
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(controller.item.title)
                .font(.title3.bold())
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let site = controller.item.site {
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
    }

    /// Never empty: the transcript to read along, or what to watch next
    /// when it is off or there is none.
    @ViewBuilder private var middle: some View {
        if controller.isTranscriptShown, let subtitles = controller.subtitles {
            TranscriptView(controller: controller, subtitles: subtitles)
        } else if controller.showsTranscript, controller.isLoadingSubtitles {
            ProgressView()
                .tint(.white)
                .accessibilityLabel("正在读取字幕")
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
        } else {
            UpNext(current: controller.item, launcher: launcher)
        }
    }
}

/// The transcript as Music shows lyrics: the line being spoken bright, the
/// rest dim, in the picture's order (the translation above the original).
/// It follows the video until the person scrolls away; tapping a line plays
/// from there.
private struct TranscriptView: View {
    let controller: PlayerController
    let subtitles: RemoteSubtitles
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var following = true
    private let anchor = UnitPoint(x: 0.5, y: 0.28)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(subtitles.cues.indices, id: \.self) { index in
                        TranscriptLine(lines: controller.transcriptLines(at: index), current: index == controller.transcriptIndex) {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            following = true
                            controller.seek(to: subtitles.cues[index].start + 0.01)
                        }
                        .id(index)
                    }
                }
                .padding(.top, 20)
                .padding(.bottom, 56)
            }
            .contentMargins(.horizontal, Theme.margin, for: .scrollContent)
            .scrollIndicators(.hidden)
            .mask { EdgeFades(top: 40, bottom: 40) }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting, following { withAnimation(.easeOut(duration: 0.2)) { following = false } }
            }
            .onChange(of: controller.transcriptIndex) { _, index in
                guard following, let index else { return }
                scroll(proxy, to: index)
            }
            .onAppear {
                if let index = controller.transcriptIndex { proxy.scrollTo(index, anchor: anchor) }
            }
            .overlay(alignment: .bottom) {
                if !following {
                    Button("回到当前句") {
                        withAnimation(.easeOut(duration: 0.2)) { following = true }
                        scroll(proxy, to: controller.transcriptIndex ?? 0)
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.glass)
                    .padding(.bottom, 8)
                    .transition(.opacity)
                }
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int) {
        if reduceMotion {
            proxy.scrollTo(index, anchor: anchor)
        } else {
            withAnimation(.smooth(duration: 0.45)) { proxy.scrollTo(index, anchor: anchor) }
        }
    }
}

private struct TranscriptLine: View {
    let lines: [ShownLine]
    let current: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.text)
                        .typesettingLanguage(line.language ?? Locale.Language(identifier: "und"), isEnabled: line.language != nil)
                        .font(line.role == .main ? .title3.weight(.bold) : .callout.weight(.medium))
                        .foregroundStyle(.white.opacity(line.role == .main ? 1 : 0.72))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .opacity(current ? 1 : (contrast == .increased ? 0.55 : 0.32))
            .scaleEffect(current || reduceMotion ? 1 : 0.96, anchor: .leading)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: current)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("从这句开始播放")
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

/// Other ready videos, the ones in progress first, then the newest unseen.
/// Tapping one plays it here, in place of this one.
private struct UpNext: View {
    @Environment(AppModel.self) private var model
    let current: RemoteItem
    let launcher: PlaybackLauncher
    /// The row just tapped, which shows a spinner until its video starts.
    @State private var starting: String?

    var body: some View {
        let items = Self.pick(from: model.items, excluding: current.id, positions: model.positions)
        if !items.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("接着看")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(items) { item in
                        Button {
                            starting = item.id
                            launcher.play(item, model: model)
                        } label: {
                            UpNextRow(
                                item: item,
                                progress: model.positions.position(for: item.id)?.fraction,
                                isStarting: launcher.isStarting && starting == item.id
                            )
                        }
                        .buttonStyle(PressableCard())
                    }
                }
                .padding(.top, 18)
                .padding(.bottom, 24)
            }
            .contentMargins(.horizontal, Theme.margin, for: .scrollContent)
            .scrollIndicators(.hidden)
            .mask { EdgeFades(top: 18, bottom: 28) }
        }
    }

    static func pick(from items: [RemoteItem], excluding id: String, positions: PositionStore) -> [RemoteItem] {
        func rank(_ item: RemoteItem) -> Int {
            if positions.position(for: item.id) != nil { return 0 }
            return positions.isWatched(item.id) ? 2 : 1
        }
        let ready = items.filter { item in
            guard item.id != id, item.state == .ready else { return false }
            if case .play = PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders) { return true }
            return false
        }
        return Array(ready.sorted { (rank($0), $1.addedAt) < (rank($1), $0.addedAt) }.prefix(6))
    }
}

private struct UpNextRow: View {
    let item: RemoteItem
    let progress: Double?
    let isStarting: Bool

    var body: some View {
        HStack(spacing: 14) {
            Color.clear
                .aspectRatio(Theme.cardAspect, contentMode: .fit)
                .overlay { CoverImage(item: item, points: 120) }
                .overlay(alignment: .bottom) {
                    if let progress, progress > 0 { WatchedLine(fraction: progress).padding(6) }
                }
                .overlay {
                    if isStarting {
                        Color.black.opacity(0.35)
                        ProgressView().tint(.white)
                    }
                }
                .clipShape(.rect(cornerRadius: Theme.cardRadius))
                .frame(width: 120)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(RemoteWording.infoLine(item))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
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
                HStack(spacing: 12) {
                    CollapseButton(action: close)
                        .shownWithControls(visible)
                    Spacer()
                    SubtitleMenu(controller: controller, look: .glass, activity: activity, isShown: visible)
                    MoreMenu(controller: controller, fullScreen: fullScreen, activity: activity, isShown: visible)
                }
                Spacer(minLength: 0)
                TransportRow(controller: controller, sideways: true, interacted: activity.interacted)
                    .shadow(color: .black.opacity(0.3), radius: 8)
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
                    PlayerScrubber(controller: controller, interacted: activity.interacted)
                }
                .shownWithControls(visible)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { reportTop($0) }
            }
            .padding(.horizontal, 8)
            .padding(.top, 12)
        }
    }
}
