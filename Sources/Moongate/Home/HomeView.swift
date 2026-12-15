import MoongateCore
import SwiftUI

/// The home page: what needs the person, one large picture, then shelves.
/// The grid under All Videos stays the place to manage the library; this
/// page is for watching.
struct HomeView: View {
    let layout: HomeLayout
    /// Opens a video's page, or a link card's fix.
    let open: (UUID) -> Void
    /// Plays at once: the picture's Play, a card's play button.
    let play: (UUID) -> Void
    let playFromBeginning: (UUID) -> Void
    /// The same context menu as the grid's, for one card.
    let menu: (UUID) -> AnyView
    let showNeedsAttention: () -> Void
    let showDestination: (LibraryWorkspaceModel.SidebarDestination) -> Void
    /// The video selected when the page comes back from its page: focus
    /// goes back to it.
    let selectedID: UUID?
    /// The card with the keyboard is the page's selection, so the Video menu
    /// and ⌘↓ act on it; nil when the page does not have the keyboard.
    let focusChanged: (UUID?) -> Void
    /// The video the picture shows; ← → turn it while it has the keyboard.
    @State private var heroID: UUID?
    @State private var focus: HomeFocusTarget?
    /// The page is one stop for Tab, like a collection; arrows move inside it.
    @FocusState private var hasKeyboard: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        GeometryReader { window in
            let available = window.size.width - Layout.contentInset * 2
            let cardWidth = HomeMetrics.cardWidth(available: available, spacing: Spacing.xxl)
            let columns = HomeMetrics.gridColumns(available: available, spacing: Spacing.xxl)
            let map = HomeFocusMap(layout: layout, heroID: heroID, gridColumns: columns)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: Spacing.xxl) {
                        if !layout.hero.isEmpty {
                            HomeHero(
                                cards: layout.hero,
                                shownID: $heroID,
                                height: HomeMetrics.heroHeight(windowHeight: window.size.height),
                                isCompact: window.size.height < HomeMetrics.compactHeroBelow,
                                isFocused: focusedID(in: .hero) != nil,
                                play: play,
                                menu: menu
                            )
                            .id(HomeFocusSection.hero)
                        }
                        if layout.attentionCount > 0 {
                            attentionBar.padding(.horizontal, Layout.contentInset)
                        }
                        ForEach(layout.shelves) { shelf in
                            HomeShelfRow(
                                shelf: shelf, cardWidth: cardWidth, focusedID: focusedID(in: .shelf(shelf.kind)),
                                open: open, play: play, playFromBeginning: playFromBeginning, menu: menu,
                                showDestination: showDestination
                            )
                            .id(HomeFocusSection.shelf(shelf.kind))
                        }
                        if !layout.grid.isEmpty {
                            LazyVGrid(
                                columns: Array(
                                    repeating: GridItem(.flexible(), spacing: Spacing.xxl, alignment: .top),
                                    count: columns
                                ),
                                alignment: .leading,
                                spacing: Spacing.xxl
                            ) {
                                ForEach(layout.grid) { card in
                                    HomeCard(
                                        card: card, isFocused: focusedID(in: .grid) == card.id,
                                        open: open, play: play, playFromBeginning: playFromBeginning, menu: menu
                                    )
                                    .id(HomeFocusTarget(section: .grid, id: card.id))
                                }
                            }
                            .padding(.horizontal, Layout.contentInset)
                        }
                    }
                    .padding(.top, layout.hero.isEmpty ? Spacing.xxl : 0)
                    .padding(.bottom, Layout.contentInset)
                }
                .onChange(of: focus) { _, target in
                    reveal(target, proxy)
                    report()
                }
            }
            .focusable()
            .focused($hasKeyboard)
            // Each card draws its own ring; the page around them does not.
            .focusEffectDisabled()
            .onMoveCommand { move($0, in: map) }
            .onKeyPress(.return) {
                guard hasKeyboard, let focus else { return .ignored }
                // The picture's one button is Play; a card opens its page.
                if focus.section == .hero { play(focus.id) } else { open(focus.id) }
                return .handled
            }
            .onChange(of: map) { old, new in focus = new.resolve(focus, previous: old) }
            .onChange(of: hasKeyboard) {
                if hasKeyboard {
                    focus = map.entry(keeping: focus, byClick: Self.isClick(NSApp.currentEvent))
                }
                report()
            }
            .onAppear {
                // Back from a video's page opened with the keyboard: on the
                // card it was opened from. The page's focus outlives the pushed
                // page; a page made anew (sidebar, search) has none.
                guard HomeFocusMap.returnsKeyboard(focus: focus, selectedID: selectedID) else { return }
                hasKeyboard = true
            }
            .task { report() }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(localizer.t(L.Home.title))
        }
    }

    /// The focused video or link on `section`, while the page has the keyboard.
    private func focusedID(in section: HomeFocusSection) -> UUID? {
        guard hasKeyboard, let focus, focus.section == section else { return nil }
        return focus.id
    }

    /// A mouse press gave the page the keyboard, not Tab.
    private static func isClick(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
    }

    private func report() {
        focusChanged(hasKeyboard ? focus?.id : nil)
    }

    private func move(_ command: MoveCommandDirection, in map: HomeFocusMap) {
        let direction: HomeFocusMap.Direction
        switch command {
        case .left: direction = .left
        case .right: direction = .right
        case .up: direction = .up
        case .down: direction = .down
        @unknown default: return
        }
        // On the picture, ← → turn it, as Next and the dots do.
        if let focus, focus.section == .hero, direction == .left || direction == .right {
            if let id = HomeHeroPaging.turn(layout.hero.map(\.id), from: focus.id, forward: direction == .right) {
                heroID = id
                self.focus = HomeFocusTarget(section: .hero, id: id)
            }
            return
        }
        focus = map.move(from: focus, direction)
    }

    /// Scrolls the page down or up to the focused row, as little as it takes;
    /// a shelf scrolls itself along to the card.
    private func reveal(_ target: HomeFocusTarget?, _ proxy: ScrollViewProxy) {
        guard hasKeyboard, let target else { return }
        withAnimation(reduceMotion ? nil : .smooth) {
            switch target.section {
            case .hero, .shelf: proxy.scrollTo(target.section)
            case .grid: proxy.scrollTo(target)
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
    @Binding var shownID: UUID?
    let height: CGFloat
    /// A low window: a lower title, so the first shelf still fits.
    let isCompact: Bool
    /// The page's keyboard is on the picture: Return plays it.
    let isFocused: Bool
    let play: (UUID) -> Void
    let menu: (UUID) -> AnyView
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
            // A frame from the video itself, as on its own page (TV2).
            HeroPicture(coverURL: card.coverURL, videoFileURL: card.videoFileURL)
                .id(card.id)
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
                Button { play(card.id) } label: {
                    Label(playTitle(card), systemImage: "play.fill")
                        .foregroundStyle(.black)
                }
                // White, not blue: the one main button of the page (12-14).
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.white)
                .controlSize(.extraLarge)
                // Return plays it while the picture has the page's keyboard.
                .overlay {
                    if isFocused {
                        Capsule()
                            .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                            .padding(-Spacing.xs)
                            .allowsHitTesting(false)
                    }
                }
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
                                .fill(.white.opacity(position == index ? 1 : contrast == .increased ? 0.6 : 0.4))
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
    /// The card with the page's keyboard, when it is on this row.
    let focusedID: UUID?
    let open: (UUID) -> Void
    let play: (UUID) -> Void
    let playFromBeginning: (UUID) -> Void
    let menu: (UUID) -> AnyView
    let showDestination: (LibraryWorkspaceModel.SidebarDestination) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            header.padding(.horizontal, Layout.contentInset)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: Spacing.xxl) {
                        ForEach(shelf.cards) { card in
                            HomeCard(
                                card: card, isFocused: card.id == focusedID,
                                open: open, play: play, playFromBeginning: playFromBeginning, menu: menu
                            )
                            .frame(width: cardWidth, height: CoverCell.height(forWidth: cardWidth))
                            .id(card.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, Layout.contentInset, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.never)
                // Along to the focused card, even one the lazy row has not made yet.
                .onChange(of: focusedID) { _, id in
                    guard let id else { return }
                    withAnimation(reduceMotion ? nil : .smooth) { proxy.scrollTo(id) }
                }
            }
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

/// A card on a shelf: the grid's cover cell, a click away from its page and
/// its play button away from playing (D2).
/// Not a button, so Tab does not stop on every card: the page is one stop
/// and the arrows move between cards. The card with the keyboard has the
/// grid's selection ring, because it is what the Video menu acts on.
private struct HomeCard: View {
    let card: ItemCard
    let isFocused: Bool
    let open: (UUID) -> Void
    let play: (UUID) -> Void
    let playFromBeginning: (UUID) -> Void
    let menu: (UUID) -> AnyView
    @State private var isHovered = false
    @Environment(\.colorSchemeContrast) private var contrast
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        CoverCell(card: card, isSelected: isFocused, isEmphasized: true)
            .contentShape(.rect)
            // VoiceOver: pressing opens the page, as a click does; the buttons
            // that show on hover are actions, so they are never out of reach.
            .accessibilityAction { open(card.id) }
            .accessibilityActions {
                if canPlay {
                    Button(localizer.t(L.Library.play)) { play(card.id) }
                }
                if card.link == nil, card.showsWatchedProgress {
                    Button(localizer.t(L.Library.playFromBeginning)) { playFromBeginning(card.id) }
                }
            }
            .onTapGesture { open(card.id) }
            // A light highlight on hover, no zoom or shadow: that is tvOS's.
            .background {
                RoundedRectangle(cornerRadius: Radius.coverRing, style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? (contrast == .increased ? 0.12 : 0.06) : 0))
                    .padding(-Spacing.xs)
            }
            .overlay {
                if isHovered, card.link == nil {
                    // In the cover's bottom corners, clear of the pin at its top:
                    // play on the left, "…" on the right.
                    GeometryReader { cell in
                        if canPlay {
                            Button(localizer.t(L.Library.play), systemImage: "play.fill") { play(card.id) }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.glass)
                                .buttonBorderShape(.circle)
                                .help(localizer.t(L.Library.play))
                                .padding(Spacing.md)
                                .environment(\.colorScheme, .dark)
                                .frame(
                                    width: cell.size.width, height: (cell.size.width * 9 / 16).rounded(),
                                    alignment: .bottomLeading
                                )
                        }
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

    /// A finished video with no task on it; anything else plays from its page.
    private var canPlay: Bool {
        card.link == nil && card.activity == nil && card.status.isComplete
    }
}
