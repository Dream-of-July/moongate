import AVFoundation
import MoongateCore
import SwiftUI

/// One video's own page, opened from the home page: its picture, what it is,
/// and the one thing to do with it. Technical facts stay in the inspector,
/// which Show Info opens beside it.
struct DetailPage: View {
    let itemID: UUID
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    /// Redraws the Play button when a position is saved or forgotten.
    @ObservedObject var positions: PlaybackPositionStore
    /// Runs a menu entry; moving to the Trash asks first in the window.
    let run: (BrowseItemEntry) -> Void
    @State private var facts = DetailFileFacts()
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @EnvironmentObject private var localizer: Localizer

    private var item: MoongateCore.LibraryItem? { workspace.item(for: itemID) }

    var body: some View {
        GeometryReader { window in
            ScrollView(.vertical) {
                if let item {
                    let card = card(for: item)
                    let main = DetailMainAction.decide(
                        card: card,
                        primary: workspace.primaryAction(for: itemID),
                        asksSubtitleChoice: workspace.platformSubtitleQuestion(for: itemID) != nil
                    )
                    let processing = main == .progress || main == .paused ? workspace.processing(for: itemID) : nil
                    VStack(alignment: .leading, spacing: Spacing.xxl) {
                        hero(
                            card, item: item, main: main, windowHeight: window.size.height,
                            hasContentBelow: processing != nil
                        )
                        if let processing {
                            stepList(processing, item: item)
                                .padding(.horizontal, Layout.contentInset)
                        }
                    }
                    .padding(.bottom, processing == nil ? 0 : Layout.contentInset)
                }
            }
        }
        .navigationTitle(item?.title ?? "")
        // The title is on the picture, large; the toolbar does not say it again.
        .toolbar(removing: .title)
        // Esc and ⌘[ go back one page, to where the page was opened from.
        .onExitCommand { browse.goBack() }
        .task(id: videoURL) { facts = await DetailFileFacts.read(videoURL) }
    }

    private var videoURL: URL? { item.flatMap { BrowseModel.coverVideoURL(for: $0, in: workspace) } }

    /// The video as its card and the inspector see it.
    private func card(for item: MoongateCore.LibraryItem) -> ItemCard {
        BrowseModel.card(
            for: item,
            processing: workspace.processing(for: itemID),
            details: workspace.queueDetails(for: itemID),
            exporting: BrowseModel.exportingActivity(for: itemID, in: workspace, localizer: localizer),
            action: workspace.primaryAction(for: itemID),
            videoFileURL: videoURL,
            watched: positions.position(for: itemID),
            localizer: localizer
        )
    }

    private var actions: BrowseItemActions { browse.itemActions(for: [itemID]) }

    // MARK: Picture

    private func hero(
        _ card: ItemCard, item: MoongateCore.LibraryItem, main: DetailMainAction, windowHeight: CGFloat,
        hasContentBelow: Bool
    ) -> some View {
        let isCompact = windowHeight < HomeMetrics.compactHeroBelow
        return ZStack(alignment: .bottomLeading) {
            HeroPicture(coverURL: card.coverURL, videoFileURL: card.videoFileURL)
                // The picture carries on under the sidebar and the toolbar.
                .backgroundExtensionEffect()
                .overlay {
                    // Only the picture is dark; the rest of the page follows
                    // the system's appearance. The text on it is always white.
                    LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                        .allowsHitTesting(false)
                }
                .accessibilityHidden(true)

            details(card, main: main, isCompact: isCompact)
                .padding(Layout.contentInset)
                .background {
                    if reduceTransparency || contrast == .increased {
                        RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                            .fill(.black.opacity(0.85))
                            .padding(Spacing.md)
                    }
                }
                .environment(\.colorScheme, .dark)
        }
        .frame(height: DetailMetrics.heroHeight(windowHeight: windowHeight, hasContentBelow: hasContentBelow))
        .frame(maxWidth: .infinity)
    }

    private func details(_ card: ItemCard, main: DetailMainAction, isCompact: Bool) -> some View {
        VStack(alignment: .leading, spacing: isCompact ? Spacing.sm : Spacing.md) {
            Text(card.title)
                .font(isCompact ? .title.bold() : .largeTitle.bold())
                .lineLimit(2)
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: Spacing.md) {
                Text(DetailWording.infoLine(
                    site: card.site, duration: facts.duration, addedAt: card.addedAt, localizer: localizer
                ))
                .lineLimit(1)
                if let badge = facts.badge {
                    Text(badge)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.xxs)
                        .overlay { RoundedRectangle(cornerRadius: Radius.control).strokeBorder(.white.opacity(0.6)) }
                }
            }
            .font(.callout)
            .foregroundStyle(.white.opacity(0.85))

            mainArea(card, main: main)
                .padding(.top, Spacing.xs)
        }
        .frame(maxWidth: 600, alignment: .leading)
    }

    // MARK: Main button

    @ViewBuilder
    private func mainArea(_ card: ItemCard, main: DetailMainAction) -> some View {
        switch main {
        case .play(let problem):
            VStack(alignment: .leading, spacing: Spacing.md) {
                // Making a copy with burned-in subtitles: the video plays meanwhile.
                if card.activity != nil { progress(card) }
                if let problem { problemLine(problem, symbol: "exclamationmark.triangle.fill") }
                HStack(alignment: .top, spacing: Spacing.lg) {
                    playButton(card)
                    roundButtons(card, main: main)
                }
            }
        case .progress:
            HStack(alignment: .center, spacing: Spacing.lg) {
                progress(card)
                roundButtons(card, main: main)
            }
        case .paused:
            VStack(alignment: .leading, spacing: Spacing.md) {
                progress(card)
                HStack(spacing: Spacing.lg) {
                    actionButton(.resume)
                    roundButtons(card, main: main)
                }
            }
        case .subtitleQuestion:
            VStack(alignment: .leading, spacing: Spacing.md) {
                if let language = workspace.platformSubtitleQuestion(for: itemID) {
                    Text(PlatformSubtitleWording.question(language, localizer: localizer))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: Spacing.md) {
                    Button(localizer.t(L.PlatformSubtitles.useOwn)) {
                        workspace.choosePlatformSubtitle(.platform, itemID: itemID)
                    }
                    Button(localizer.t(L.PlatformSubtitles.useAI)) {
                        workspace.choosePlatformSubtitle(.ai, itemID: itemID)
                    }
                    roundButtons(card, main: main)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        case .problem(let message, let fix):
            VStack(alignment: .leading, spacing: Spacing.md) {
                problemLine(message, symbol: card.status.symbol)
                HStack(spacing: Spacing.lg) {
                    if let fix { actionButton(fix) }
                    roundButtons(card, main: main)
                }
            }
        case .missingFile:
            VStack(alignment: .leading, spacing: Spacing.md) {
                problemLine(localizer.t(L.Library.videoMovedDetail), symbol: "questionmark.folder")
                HStack(spacing: Spacing.lg) {
                    actionButton(.locateFile)
                    roundButtons(card, main: main)
                }
            }
        case .waiting(let status, let text, let start):
            VStack(alignment: .leading, spacing: Spacing.md) {
                LibraryStatusLabel(status: status, text: text, lineLimit: 2)
                HStack(spacing: Spacing.lg) {
                    if let start { actionButton(start) }
                    roundButtons(card, main: main)
                }
            }
        case .action(let action):
            HStack(spacing: Spacing.lg) {
                actionButton(action)
                roundButtons(card, main: main)
            }
        case .none:
            roundButtons(card, main: main)
        }
    }

    /// The page's one main button: white, not blue (12-14), with a thin line
    /// under it for how much was watched.
    private func playButton(_ card: ItemCard) -> some View {
        let watched = card.showsWatchedProgress ? card.watched : nil
        return VStack(spacing: Spacing.sm) {
            Button { browse.open(itemID) } label: {
                Label(
                    watched.map { localizer.t(L.Home.resumeMinutesLeft, HomeShelves.minutesLeft($0)) }
                        ?? localizer.t(L.Library.play),
                    systemImage: "play.fill"
                )
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
            }
            .modifier(DetailMainButtonStyle())
            if let watched {
                Capsule()
                    .fill(.white.opacity(0.3))
                    .overlay(alignment: .leading) {
                        GeometryReader { bar in
                            Capsule().fill(.white).frame(width: bar.size.width * watched.fraction)
                        }
                    }
                    .frame(height: 3)
                    .padding(.horizontal, Spacing.lg)
                    .accessibilityHidden(true)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// A fix or another card action in the main button's place.
    private func actionButton(_ action: LibraryWorkspaceModel.ItemAction) -> some View {
        Button {
            browse.perform(action, on: itemID)
        } label: {
            Label(
                LibraryDisplay.actionTitle(
                    action, componentsOutdated: workspace.componentsAreOutdated(for: itemID), localizer: localizer
                ),
                systemImage: LibraryDisplay.actionSymbol(action)
            )
            .foregroundStyle(.black)
        }
        .modifier(DetailMainButtonStyle())
    }

    /// The reason is read, so it is white; only the symbol is orange.
    private func problemLine(_ message: String, symbol: String) -> some View {
        Label {
            Text(message)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
    }

    private func progress(_ card: ItemCard) -> some View {
        let activity = card.activity
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack {
                Text(card.statusText(in: .listColumn))
                    .lineLimit(1)
                Spacer(minLength: Spacing.md)
                if let activity, let percent = DetailWording.percent(activity) {
                    Text(percent).monospacedDigit()
                }
            }
            .font(.callout)
            .foregroundStyle(.white)
            ProgressView(value: activity?.shownProgress)
                .progressViewStyle(.linear)
                .tint(.white)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: DetailMetrics.progressWidth)
        .accessibilityElement(children: .combine)
    }

    // MARK: Round buttons

    /// From Beginning (only when Play goes on where it was left), Pin, and
    /// "…" with what the page shows nowhere else.
    private func roundButtons(_ card: ItemCard, main: DetailMainAction) -> some View {
        let actions = actions
        let menu = DetailMenu.actions(actions, main: main)
        let isPinned = card.isPinned
        return HStack(spacing: Spacing.md) {
            if case .play = main, actions.entry(.playFromBeginning) != nil {
                roundButton(L.Library.playFromBeginning, systemImage: "gobackward") {
                    browse.open(itemID, fromBeginning: true)
                }
            }
            roundButton(isPinned ? L.Library.unpin : L.Library.pin, systemImage: isPinned ? "pin.slash" : "pin") {
                workspace.setPinned(!isPinned, itemID: itemID)
            }
            if !BrowseItemMenu.groups(menu).isEmpty {
                Menu {
                    BrowseItemMenu(
                        actions: menu,
                        componentsOutdated: { workspace.componentsAreOutdated(for: $0) },
                        shareURL: { browse.fileURL(for: $0) },
                        run: run
                    )
                } label: {
                    Label(localizer.t(L.Models.moreActions), systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                }
                .menuIndicator(.hidden)
                .menuStyle(.button)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.extraLarge)
                .fixedSize()
                .help(localizer.t(L.Models.moreActions))
            }
        }
    }

    private func roundButton(_ key: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(localizer.t(key), systemImage: systemImage, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.extraLarge)
            .help(localizer.t(key))
    }

    // MARK: Steps

    /// The steps this task really takes, the current one in the primary colour.
    @ViewBuilder
    private func stepList(_ processing: ProcessingSummary, item: MoongateCore.LibraryItem) -> some View {
        let steps = DetailSteps.make(
            configuration: processing.configuration, state: processing.state,
            downloads: LibraryDisplay.sourceSite(item) != nil
        )
        if !steps.isEmpty {
            HStack(spacing: Spacing.lg) {
                ForEach(steps) { step in
                    Label {
                        Text(localizer.t(DetailSteps.titleKey(step.kind)))
                            .fontWeight(step.state == .current ? .semibold : .regular)
                    } icon: {
                        Image(systemName: Self.symbol(step.state))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(step.state == .current ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .accessibilityValue(Self.stateValue(step.state, localizer: localizer))
                }
            }
            .font(.callout)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(localizer.t(L.Detail.steps))
        }
    }

    private static func symbol(_ state: DetailStep.State) -> String {
        switch state {
        case .done: return "checkmark.circle.fill"
        case .current: return "circle.inset.filled"
        case .upcoming: return "circle"
        }
    }

    private static func stateValue(_ state: DetailStep.State, localizer: Localizer) -> String {
        switch state {
        case .done: return localizer.t(L.Library.completed)
        case .current: return localizer.t(L.Library.processing)
        case .upcoming: return ""
        }
    }
}

/// The white main button of the home page and a video's page.
struct DetailMainButtonStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.white)
            .controlSize(.extraLarge)
    }
}

/// The video's height on the page. With nothing under it, as for most
/// videos, the picture fills the window rather than leave an empty band;
/// with the steps of a task under it, it leaves them room.
enum DetailMetrics {
    static func heroHeight(windowHeight: CGFloat, hasContentBelow: Bool) -> CGFloat {
        guard hasContentBelow else { return max(windowHeight, 240) }
        return min(max(windowHeight * 0.62, 240), 720)
    }

    /// Room for "正在翻译字幕 · 剩余 3 分钟" and its percentage on one line.
    static let progressWidth: CGFloat = 360
}

/// What the page reads from the video file itself: its length and its size.
struct DetailFileFacts: Equatable {
    var duration: Double?
    var badge: String?

    static func read(_ url: URL?) async -> DetailFileFacts {
        guard let url else { return DetailFileFacts() }
        let asset = AVURLAsset(url: url)
        var facts = DetailFileFacts()
        if let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 {
            facts.duration = duration
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize) {
            facts.badge = DetailWording.resolutionBadge(width: abs(size.width), height: abs(size.height))
        }
        return facts
    }
}
