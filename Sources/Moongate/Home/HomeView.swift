import MoongateCore
import SwiftUI

/// The home page: what needs the person, one large picture, then shelves.
/// The grid under All Videos stays the place to manage the library; this
/// page is for watching.
struct HomeView: View {
    let layout: HomeLayout
    /// Opens a video's page, or a link card's fix.
    let open: (UUID) -> Void
    /// The same context menu as the grid's, for one card.
    let menu: (UUID) -> AnyView
    let showNeedsAttention: () -> Void
    let showDestination: (LibraryWorkspaceModel.SidebarDestination) -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        GeometryReader { window in
            let available = window.size.width - Layout.contentInset * 2
            let cardWidth = HomeMetrics.cardWidth(available: available, spacing: Spacing.xxl)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Spacing.xxl) {
                    if !layout.hero.isEmpty {
                        HomeHero(
                            cards: layout.hero,
                            height: HomeMetrics.heroHeight(windowHeight: window.size.height),
                            isCompact: window.size.height < HomeMetrics.compactHeroBelow,
                            open: open,
                            menu: menu
                        )
                    }
                    if layout.attentionCount > 0 {
                        attentionBar.padding(.horizontal, Layout.contentInset)
                    }
                    ForEach(layout.shelves) { shelf in
                        HomeShelfRow(
                            shelf: shelf, cardWidth: cardWidth, open: open, menu: menu,
                            showDestination: showDestination
                        )
                    }
                    if !layout.grid.isEmpty {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: CoverCell.minimumWidth), spacing: Spacing.xxl)],
                            alignment: .leading,
                            spacing: Spacing.xxl
                        ) {
                            ForEach(layout.grid) { card in
                                HomeCard(card: card, open: open, menu: menu)
                            }
                        }
                        .padding(.horizontal, Layout.contentInset)
                    }
                }
                .padding(.top, layout.hero.isEmpty ? Spacing.xxl : 0)
                .padding(.bottom, Layout.contentInset)
            }
        }
    }

    /// Only while something needs the person; it leads to Needs Attention.
    private var attentionBar: some View {
        Button(action: showNeedsAttention) {
            Label {
                HStack(spacing: Spacing.xs) {
                    Text(localizer.t(L.Home.needsAttentionCount, layout.attentionCount))
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }
}

// MARK: Picture

/// The large picture: one video at a time, never turning by itself, so the
/// Play button never changes video under the pointer or VoiceOver. Dots and
/// Next turn it.
private struct HomeHero: View {
    let cards: [ItemCard]
    let height: CGFloat
    /// A low window: a lower title, so the first shelf still fits.
    let isCompact: Bool
    let open: (UUID) -> Void
    let menu: (UUID) -> AnyView
    @State private var shownID: UUID?
    @State private var isHovered = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @EnvironmentObject private var localizer: Localizer

    private var index: Int {
        shownID.flatMap { id in cards.firstIndex { $0.id == id } } ?? 0
    }

    private var card: ItemCard { cards[min(index, cards.count - 1)] }

    /// Reduce Transparency or Increase Contrast: a solid backing behind the text.
    private var needsSolidBacking: Bool { reduceTransparency || contrast == .increased }

    var body: some View {
        let card = card
        ZStack(alignment: .bottomLeading) {
            Color.black
                .overlay {
                    VideoThumbnail(
                        url: card.coverURL, cornerRadius: 0, placeholderFont: .largeTitle,
                        videoFileURL: card.videoFileURL, showsProgressWhileLoading: false
                    )
                }
                .clipped()
                // The picture carries on under the sidebar and the toolbar.
                .backgroundExtensionEffect()
                .overlay {
                    // Dark at the bottom in light and dark appearance alike: the text is always white.
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.7)],
                        startPoint: .center, endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                }
                .accessibilityHidden(true)

            details(card)
                .padding(Layout.contentInset)
                .background {
                    if needsSolidBacking {
                        RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                            .fill(.black.opacity(0.85))
                            .padding(Spacing.md)
                    }
                }
                .environment(\.colorScheme, .dark)
        }
        .overlay(alignment: .bottomTrailing) { paging.padding(Layout.contentInset) }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .onHover { isHovered = $0 }
        .onChange(of: cards.map(\.id)) { _, ids in
            if let shownID, !ids.contains(shownID) { self.shownID = nil }
        }
    }

    private func details(_ card: ItemCard) -> some View {
        VStack(alignment: .leading, spacing: isCompact ? Spacing.sm : Spacing.md) {
            Text(card.title)
                .font(isCompact ? .title.bold() : .largeTitle.bold())
                .lineLimit(2)
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            let info = card.statusText(in: .cover)
            if !info.isEmpty {
                Text(info)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
            }
            HStack(spacing: Spacing.lg) {
                Button { open(card.id) } label: {
                    Label(playTitle(card), systemImage: "play.fill")
                        .foregroundStyle(.black)
                }
                // White, not blue: the one main button of the page (12-14).
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .controlSize(.extraLarge)
                Menu { menu(card.id) } label: {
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
            .padding(.top, Spacing.xs)
        }
        .frame(maxWidth: 560, alignment: .leading)
    }

    private func playTitle(_ card: ItemCard) -> String {
        guard card.showsWatchedProgress, let watched = card.watched else { return localizer.t(L.Library.play) }
        return localizer.t(L.Home.resumeMinutesLeft, HomeShelves.minutesLeft(watched))
    }

    /// The dots are always there with more than one video; Next only while
    /// the pointer is over the picture.
    @ViewBuilder
    private var paging: some View {
        if cards.count > 1 {
            HStack(spacing: Spacing.lg) {
                HStack(spacing: Spacing.sm) {
                    ForEach(Array(cards.enumerated()), id: \.element.id) { position, card in
                        Button { shownID = card.id } label: {
                            Circle()
                                .fill(.white.opacity(position == index ? 1 : 0.4))
                                .frame(width: 7, height: 7)
                                .padding(Spacing.xxs)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(localizer.t(L.Home.heroPage, position + 1, cards.count))
                        .accessibilityAddTraits(position == index ? .isSelected : [])
                    }
                }
                if isHovered {
                    Button(localizer.t(L.Home.heroNext), systemImage: "chevron.forward") {
                        shownID = cards[(index + 1) % cards.count].id
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .help(localizer.t(L.Home.heroNext))
                    .environment(\.colorScheme, .dark)
                }
            }
        }
    }
}

// MARK: Shelves

private struct HomeShelfRow: View {
    let shelf: HomeShelf
    let cardWidth: CGFloat
    let open: (UUID) -> Void
    let menu: (UUID) -> AnyView
    let showDestination: (LibraryWorkspaceModel.SidebarDestination) -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            header.padding(.horizontal, Layout.contentInset)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: Spacing.xxl) {
                    ForEach(shelf.cards) { card in
                        HomeCard(card: card, open: open, menu: menu)
                            .frame(width: cardWidth, height: CoverCell.height(forWidth: cardWidth))
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, Layout.contentInset, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.never)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private var title: String {
        switch shelf.kind {
        case .continueWatching: localizer.t(L.Home.continueWatching)
        case .processing: localizer.t(L.Home.processing)
        case .recentlyAdded: localizer.t(L.Home.recentlyAdded)
        case .pinned: localizer.t(L.Library.pinned)
        case .tag(let name): name
        }
    }

    /// An arrow only where the row has a place to go.
    @ViewBuilder
    private var header: some View {
        let label = Text(title).font(.title3.weight(.semibold))
        if let destination = shelf.destination {
            Button { showDestination(destination) } label: {
                HStack(spacing: Spacing.xs) {
                    label
                    Image(systemName: "chevron.forward")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHint(localizer.t(L.Home.seeAll))
        } else {
            label.accessibilityAddTraits(.isHeader)
        }
    }
}

/// A card on a shelf: the grid's cover cell, a click away from playing.
private struct HomeCard: View {
    let card: ItemCard
    let open: (UUID) -> Void
    let menu: (UUID) -> AnyView
    @State private var isHovered = false
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        Button { open(card.id) } label: {
            CoverCell(card: card, isSelected: false, isEmphasized: true)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // A light highlight on hover, no zoom or shadow: that is tvOS's.
        .background {
            RoundedRectangle(cornerRadius: Radius.coverRing, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.06 : 0))
                .padding(-Spacing.xs)
        }
        .overlay {
            if isHovered, card.link == nil {
                // In the cover's bottom corner, clear of the pin at its top.
                GeometryReader { cell in
                    Menu { menu(card.id) } label: {
                        Label(localizer.t(L.Models.moreActions), systemImage: "ellipsis")
                            .labelStyle(.iconOnly)
                    }
                    .menuIndicator(.hidden)
                    .menuStyle(.button)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .fixedSize()
                    .help(localizer.t(L.Models.moreActions))
                    .padding(Spacing.md)
                    .environment(\.colorScheme, .dark)
                    .frame(
                        width: cell.size.width, height: (cell.size.width * 9 / 16).rounded(),
                        alignment: .bottomTrailing
                    )
                }
            }
        }
        .onHover { isHovered = $0 }
        .contextMenu { menu(card.id) }
    }
}
