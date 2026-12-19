import MoongateCore
import MoongateRemoteHost
import SwiftUI

/// One video's own page, opened from its 查看详情 and from a card that cannot
/// play yet: its picture, what it is, and the one thing to do with it.
/// Technical facts stay in the inspector, which Show Info opens beside it.
struct DetailPage: View {
    let itemID: UUID
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    /// Redraws the Play button when a position is saved or forgotten.
    @ObservedObject var positions: PlaybackPositionStore
    /// Runs a menu entry; moving to the Trash asks first in the window.
    let run: (BrowseItemEntry) -> Void
    @EnvironmentObject private var localizer: Localizer

    @State private var showingSummary = false
    @State private var savedSummaryRequest: SavedSummaryRequest?
    @Environment(\.scenePhase) private var scene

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
                        // The home page's picture, the same component (12-16).
                        HeroBanner(
                            card: card, subtitles: DetailWording.subtitles(item, localizer: localizer),
                            height: DetailMetrics.heroHeight(
                                windowHeight: window.size.height, hasContentBelow: processing != nil
                            )
                        ) {
                            mainArea(card, main: main)
                        } accessory: {
                            EmptyView()
                        }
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
        .sheet(isPresented: HostFeatures.videoSummary ? $showingSummary : .constant(false)) {
            if let source = workspace.subtitleSource(for: itemID), let item, let videoURL {
                SummarySheet(source: source, title: item.title, video: videoURL, sourceIsCurrent: {
                    guard let active = workspace.subtitleSource(for: itemID) else { return false }
                    return active.key == source.key && active.root == source.root
                        && self.videoURL == videoURL && self.item?.title == item.title
                }, settings: {
                    workspace.appModel.settings
                }) { seconds in
                    workspace.play(itemID: itemID, at: seconds)
                }
                .id(source.key)
            } else {
                Button(localizer.t(L.Common.close)) { showingSummary = false }.padding()
            }
        }
        .sheet(item: $savedSummaryRequest) { request in
            SavedSummarySheet(request: request, currentRequest: { self.savedSummarySelection })
        }
        .onDisappear { savedSummaryRequest = nil }
        // The title is on the picture, large; the toolbar does not say it again.
        .toolbar(removing: .title)
        // Esc and ⌘[ go back one page, to where the page was opened from.
        .onExitCommand { browse.goBack() }
    }

    private var videoURL: URL? { item.flatMap { BrowseModel.coverVideoURL(for: $0, in: workspace) } }

    private var savedSummarySelection: SavedSummaryRequest? {
        guard !HostFeatures.videoSummary, scene == .active, browse.openItemID == itemID,
              workspace.sidebarDestination != .home, workspace.accessProblem == nil, !workspace.isUnsaved(itemID),
              let item, item.onlinePlayback != true, let version = item.latestVersion,
              SavedVideoSummary.canOffer(version) else { return nil }
        return .init(itemID: itemID, version: version, root: version.root(default: ViewModel.appDownloadsDirectory),
                     title: item.title)
    }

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

    // MARK: Main button

    @ViewBuilder
    private func mainArea(_ card: ItemCard, main: DetailMainAction) -> some View {
        switch main {
        case .play(let problem):
            VStack(alignment: .leading, spacing: Spacing.md) {
                // Making a copy with burned-in subtitles: the video plays meanwhile.
                if card.activity != nil { progress(card) }
                if let problem { problemLine(problem, symbol: "exclamationmark.triangle.fill") }
                HStack(spacing: Spacing.lg) {
                    playButton(card)
                    moreButton(main: main)
                }
            }
        case .progress:
            HStack(alignment: .center, spacing: Spacing.lg) {
                progress(card)
                moreButton(main: main)
            }
        case .paused:
            VStack(alignment: .leading, spacing: Spacing.md) {
                progress(card)
                HStack(spacing: Spacing.lg) {
                    actionButton(.resume)
                    moreButton(main: main)
                }
            }
        case .subtitleQuestion:
            VStack(alignment: .leading, spacing: Spacing.md) {
                if let language = workspace.platformSubtitleQuestion(for: itemID) {
                    Text(PlatformSubtitleWording.question(language, localizer: localizer))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Two answers of the same weight, as tall as "…" beside them.
                HStack(spacing: Spacing.lg) {
                    Button(localizer.t(L.PlatformSubtitles.useOwn)) {
                        workspace.choosePlatformSubtitle(.platform, itemID: itemID)
                    }
                    .buttonStyle(HeroGlassCapsuleButtonStyle())
                    Button(localizer.t(L.PlatformSubtitles.useAI)) {
                        workspace.choosePlatformSubtitle(.ai, itemID: itemID)
                    }
                    .buttonStyle(HeroGlassCapsuleButtonStyle())
                    moreButton(main: main)
                }
            }
        case .problem(let message, let fix):
            VStack(alignment: .leading, spacing: Spacing.md) {
                problemLine(message, symbol: card.status.symbol)
                HStack(spacing: Spacing.lg) {
                    if let fix { actionButton(fix) }
                    moreButton(main: main)
                }
            }
        case .missingFile:
            VStack(alignment: .leading, spacing: Spacing.md) {
                problemLine(localizer.t(L.Library.videoMovedDetail), symbol: "questionmark.folder")
                HStack(spacing: Spacing.lg) {
                    actionButton(.locateFile)
                    moreButton(main: main)
                }
            }
        case .waiting(let status, let text, let start):
            VStack(alignment: .leading, spacing: Spacing.md) {
                LibraryStatusLabel(status: status, text: text, lineLimit: 2)
                HStack(spacing: Spacing.lg) {
                    if let start { actionButton(start) }
                    moreButton(main: main)
                }
            }
        case .action(let action):
            HStack(spacing: Spacing.lg) {
                actionButton(action)
                moreButton(main: main)
            }
        case .none:
            moreButton(main: main)
        }
    }

    /// The page's one main button: white, not blue (12-14); how much is
    /// left is on the info line above it.
    private func playButton(_ card: ItemCard) -> some View {
        ResumeButton(card: card, localizer: localizer) { browse.open(itemID) }
    }

    /// A fix or another card action in the main button's place: the same
    /// white capsule as Play.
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
        }
        .buttonStyle(HeroCapsuleButtonStyle())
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

    // MARK: "…"

    /// Everything else, Play from Beginning and Pin included (12-16): the
    /// video's own menu less what the page already shows.
    @ViewBuilder
    private func moreButton(main: DetailMainAction) -> some View {
        let menu = DetailMenu.actions(actions, main: main)
        let otherActions = !BrowseItemMenu.groups(menu).isEmpty
        let canShowSaved = savedSummarySelection != nil
        if otherActions || canShowSaved {
            MoreMenuButton(title: localizer.t(L.Models.moreActions), diameter: HeroButtonMetrics.capsuleHeight) {
                if HostFeatures.videoSummary, videoURL != nil, let version = item?.latestVersion,
                   version.artifacts.contains(where: { SubtitleSource.subtitleRoles.contains($0.role) }) {
                    Button(localizer.t(L.Summary.title), systemImage: "text.document") { showingSummary = true }
                    Divider()
                }
                if canShowSaved {
                    Button(SavedSummarySheet.label(localizer.resolved), systemImage: "text.document") {
                        savedSummaryRequest = savedSummarySelection
                    }
                    if otherActions { Divider() }
                }
                BrowseItemMenu(
                    actions: menu,
                    componentsOutdated: { workspace.componentsAreOutdated(for: $0) },
                    shareURL: { browse.fileURL(for: $0) },
                    run: run
                )
            }
        }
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
