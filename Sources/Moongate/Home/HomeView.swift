import MoongateCore
import SwiftUI

/// The home page: one large picture that fills the first screen, then
/// shelves. The grid under All Videos stays the place to manage the library;
/// this page is for watching. What needs the person is in the sidebar.
struct HomeView: View {
    let layout: HomeLayout
    /// What a click on a card does (D1): a video that plays here plays at
    /// once, as in the grid; anything else opens its page; a link card, its fix.
    let open: (UUID) -> Void
    /// Plays at once: the picture's Play, a card's play button.
    let play: (UUID) -> Void
    let playFromBeginning: (UUID) -> Void
    /// The video's own page (查看详情), now that a click plays.
    let showDetail: (UUID) -> Void
    /// The same context menu as the grid's, for one card.
    let menu: (UUID) -> AnyView
    /// The subtitles' language of a video on the picture, from its record.
    let subtitles: (UUID) -> String?
    let showDestination: (LibraryWorkspaceModel.SidebarDestination) -> Void
    let keyboardOpen: (HomeFocusTarget) -> Void
    let keyboardReturn: HomeKeyboardReturnReceipt?
    let takeKeyboardReturn: (UUID, HomeFocusTarget?, UUID?) -> HomeFocusTarget?
    /// The card with the keyboard is the page's selection, so the Video menu
    /// and ⌘↓ act on it; nil when the page does not have the keyboard.
    let focusChanged: (UUID?) -> Void
    /// The video the picture shows; ← → turn it while it has the keyboard.
    @State private var heroID: UUID?
    @State private var focus: HomeFocusTarget?
    /// The page is one stop for Tab, like a collection; arrows move inside it.
    @FocusState private var hasKeyboard: Bool
    @Environment(\.appearsActive) private var windowAppearsActive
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
                                isFocused: focusedID(in: .hero) != nil,
                                subtitles: subtitles,
                                play: play,
                                menu: menu,
                                isPlayingSomething: PlayerWindowModel.shared.isOpen
                            )
                            .id(HomeFocusSection.hero)
                        }
                        ForEach(layout.shelves) { shelf in
                            HomeShelfRow(
                                shelf: shelf, cardWidth: cardWidth, focusedID: focusedID(in: .shelf(shelf.kind)),
                                open: open, play: play, playFromBeginning: playFromBeginning, showDetail: showDetail,
                                menu: menu, showDestination: showDestination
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
                                        card: card, isFocused: focusedID(in: .grid) == card.id, showsProgress: false,
                                        open: open, play: play, playFromBeginning: playFromBeginning,
                                        showDetail: showDetail, menu: menu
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
                .overlay {
                    if layout.onlyNeedsAttention { attentionState }
                }
                .onChange(of: focus) { _, target in
                    reveal(map.keyboardTarget(target, ownsKeyboard: hasKeyboard), proxy)
                    report(in: map)
                }
            }
            // Without cards, the system buttons on the empty/attention view
            // keep their own Tab stops and rings. There is no invisible card
            // collection stop in front of them.
            .focusable(map.acceptsCollectionKeyboard)
            .focused($hasKeyboard)
            .focusEffectDisabled(map.acceptsCollectionKeyboard)
            .onMoveCommand(perform: map.acceptsCollectionKeyboard ? { move($0, in: map) } : nil)
            .onKeyPress(.return) {
                guard let focus = map.keyboardTarget(focus, ownsKeyboard: hasKeyboard) else { return .ignored }
                keyboardOpen(focus)
                return .handled
            }
            .onChange(of: map) { old, new in
                if !new.acceptsCollectionKeyboard {
                    hasKeyboard = false
                    focus = nil
                    report(in: new)
                } else {
                    focus = new.resolve(focus, previous: old)
                }
            }
            .onChange(of: hasKeyboard) {
                if hasKeyboard, map.acceptsCollectionKeyboard {
                    focus = map.entry(keeping: focus, byClick: Self.isClick(NSApp.currentEvent))
                }
                report(in: map)
            }
            .onChange(of: keyboardReturn?.id, initial: true) {
                guard let receipt = keyboardReturn else { return }
                let renderedTarget = map.keyboardReturnTarget(
                    receipt.target, windowIsActive: windowAppearsActive,
                    ownsKeyboard: hasKeyboard, focus: focus
                )
                // Take and apply synchronously. The shell also checks its
                // current projection, not this render's captured card map.
                guard let restore = takeKeyboardReturn(receipt.id, renderedTarget, heroID) else { return }
                focus = restore
                hasKeyboard = true
            }
            .task { report(in: map) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(localizer.t(L.Home.title))
        }
        // The picture says where you are, and the sidebar does; the toolbar
        // does not write 首页 over the picture. The window keeps its title.
        .toolbar(removing: .title)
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

    private func report(in map: HomeFocusMap) {
        focusChanged(map.keyboardTarget(focus, ownsKeyboard: hasKeyboard)?.id)
    }

    private func move(_ command: MoveCommandDirection, in map: HomeFocusMap) {
        guard hasKeyboard, map.acceptsCollectionKeyboard else { return }
        let active = map.keyboardTarget(focus, ownsKeyboard: hasKeyboard)
        let direction: HomeFocusMap.Direction
        switch command {
        case .left: direction = .left
        case .right: direction = .right
        case .up: direction = .up
        case .down: direction = .down
        @unknown default: return
        }
        // On the picture, ← → turn it, as Next and the dots do.
        if let focus = active, focus.section == .hero, direction == .left || direction == .right {
            if let id = HomeHeroPaging.turn(layout.hero.map(\.id), from: focus.id, forward: direction == .right) {
                heroID = id
                self.focus = HomeFocusTarget(section: .hero, id: id)
            }
            return
        }
        focus = map.move(from: active, direction)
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

    /// Everything in the library needs the person: rather than an empty page,
    /// how many, and the way to them. Otherwise only the sidebar says it.
    private var attentionState: some View {
        ContentUnavailableView {
            Label(
                localizer.t(L.Home.needsAttentionCount, layout.attentionCount),
                systemImage: "exclamationmark.triangle"
            )
        } actions: {
            Button(localizer.t(L.Home.seeAll)) { showDestination(.needsAttention) }
        }
    }
}

// MARK: Picture

/// The large picture: one video at a time. It plays its video silently for
/// a while, then the next one comes, but never while the pointer or the
/// keyboard is on it, with VoiceOver, or once someone turned it this visit
/// (`HomeHeroMotion`), so Play never changes video under anyone. Dots and
/// Next turn it. It is the video's page's picture too (`HeroBanner`).
private struct HomeHero: View {
    let cards: [ItemCard]
    @Binding var shownID: UUID?
    let height: CGFloat
    /// The page's keyboard is on the picture: Return plays it.
    let isFocused: Bool
    let subtitles: (UUID) -> String?
    let play: (UUID) -> Void
    let menu: (UUID) -> AnyView
    /// A video plays in its window: the picture stays still meanwhile.
    var isPlayingSomething = false
    @State private var isHovered = false
    @State private var preview = HeroVideoPreview()
    /// Turned by a click, a key or a dot this visit: no more turning by itself.
    @State private var touched = false
    /// The video the picture last turned to by itself.
    @State private var turnedTo: UUID?
    /// Done with the shown video, waiting for the pointer or keyboard to leave.
    @State private var waitsToTurn = false
    @State private var round = 0
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @EnvironmentObject private var localizer: Localizer

    private var index: Int {
        shownID.flatMap { id in cards.firstIndex { $0.id == id } } ?? 0
    }

    private var card: ItemCard { cards[min(index, cards.count - 1)] }

    var body: some View {
        let card = card
        HeroBanner(card: card, subtitles: subtitles(card.id), height: height, preview: preview) {
            HStack(spacing: Spacing.lg) {
                ResumeButton(card: card, localizer: localizer) { play(card.id) }
                // Return plays it while the picture has the page's keyboard.
                .overlay {
                    if isFocused {
                        Capsule()
                            .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                            .padding(-Spacing.xs)
                            .allowsHitTesting(false)
                    }
                }
                MoreMenuButton(
                    title: localizer.t(L.Models.moreActions), diameter: HeroButtonMetrics.capsuleHeight
                ) { menu(card.id) }
            }
        } accessory: {
            paging
        }
        .onHover { isHovered = $0 }
        .onChange(of: cards.map(\.id)) { _, ids in
            if let shownID, !ids.contains(shownID) { self.shownID = nil }
        }
        .onChange(of: shownID) { _, id in
            // Arrow keys on the page turn it through the binding.
            if id != turnedTo { touched = true }
        }
        .onChange(of: isHovered || isFocused) { _, engaged in
            if !engaged, waitsToTurn { round += 1 }
        }
        .task(id: MotionKey(card: card.id, active: appearsActive, reduceMotion: reduceMotion,
                            playing: isPlayingSomething, round: round)) {
            await move(card)
        }
        .onDisappear { preview.stop() }
    }

    private struct MotionKey: Hashable {
        let card: UUID
        let active: Bool
        let reduceMotion: Bool
        let playing: Bool
        let round: Int
    }

    /// Rests, plays the shown video silently and fades back, or rests a
    /// little longer when it may not move; then turns to the next video when
    /// nothing speaks against it. Any change cancels it and starts again.
    private func move(_ card: ItemCard) async {
        if !waitsToTurn {
            let plays = HomeHeroMotion.plays(
                hasFile: card.videoFileURL != nil, isWindowActive: appearsActive, reducesMotion: reduceMotion,
                isLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, isPlayingSomething: isPlayingSomething
            )
            if plays, let url = card.videoFileURL {
                guard await rest(HomeHeroMotion.delay) else { return preview.stop() }
                let resume = card.watched.map(\.seconds)
                preview.start(url: url, at: HomeHeroMotion.startTime(resume: resume, duration: card.watched?.duration ?? 0))
                guard await rest(HomeHeroMotion.length) else { return preview.stop() }
                preview.settle()
                guard await rest(0.8) else { return preview.stop() }
                preview.stop()
            } else {
                preview.stop()
                guard await rest(HomeHeroMotion.stillDwell) else { return }
            }
        }
        guard HomeHeroMotion.advances(
            touched: touched, isHovered: isHovered, isFocused: isFocused, reducesMotion: reduceMotion,
            voiceOver: NSWorkspace.shared.isVoiceOverEnabled, isPlayingSomething: isPlayingSomething, pages: cards.count
        ) else {
            // Turned later, once the pointer or the keyboard leaves.
            waitsToTurn = !touched && cards.count > 1
            return
        }
        waitsToTurn = false
        let next = cards[(index + 1) % cards.count].id
        turnedTo = next
        withAnimation(.smooth(duration: 0.8)) { shownID = next }
    }

    private func rest(_ seconds: Double) async -> Bool {
        do {
            try await Task.sleep(for: .seconds(seconds))
            return true
        } catch {
            return false
        }
    }

    /// The dots are always there with more than one video; Next only while
    /// the pointer is over the picture. Its room is kept, so the title does
    /// not wrap anew as the pointer comes and goes.
    @ViewBuilder
    private var paging: some View {
        if cards.count > 1 {
            HStack(spacing: Spacing.lg) {
                HStack(spacing: Spacing.sm) {
                    ForEach(Array(cards.enumerated()), id: \.element.id) { position, card in
                        Button {
                            touched = true
                            shownID = card.id
                        } label: {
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
                Button(localizer.t(L.Home.heroNext), systemImage: "chevron.forward") {
                    touched = true
                    shownID = cards[(index + 1) % cards.count].id
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help(localizer.t(L.Home.heroNext))
                .opacity(isHovered ? 1 : 0)
                // Hidden, it keeps its room but is out of reach: no click,
                // no Tab stop, nothing for VoiceOver.
                .disabled(!isHovered)
                .accessibilityHidden(!isHovered)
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
    let showDetail: (UUID) -> Void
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
                                showsProgress: shelf.kind == .continueWatching,
                                open: open, play: play, playFromBeginning: playFromBeginning,
                                showDetail: showDetail, menu: menu
                            )
                            .frame(width: cardWidth, height: CoverCell.height(forWidth: cardWidth))
                            .id(card.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, Layout.contentInset, for: .scrollContent)
                // The row clips: room for the ring and the hover highlight,
                // which reach this far past the cover.
                .contentMargins(.vertical, CoverFrame.ringGap, for: .scrollContent)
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
        let label = Text(title).font(.system(size: FontSize.shelfTitle, weight: .bold))
        if let destination = shelf.destination {
            Button { showDestination(destination) } label: {
                HStack(spacing: Spacing.xs) {
                    label
                    Image(systemName: "chevron.forward")
                        .font(.title3.weight(.semibold))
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

/// A card on a shelf: the grid's cover cell. A click plays it when it plays
/// here, as in the grid, and otherwise opens its page (D1); its page is also
/// in "…" and the context menu (查看详情).
/// Not a button, so Tab does not stop on every card: the page is one stop
/// and the arrows move between cards. The card with the keyboard has the
/// grid's selection ring, because it is what the Video menu acts on.
private struct HomeCard: View {
    let card: ItemCard
    let isFocused: Bool
    /// 继续观看's cards say where they were left; the others do not.
    let showsProgress: Bool
    let open: (UUID) -> Void
    let play: (UUID) -> Void
    let playFromBeginning: (UUID) -> Void
    let showDetail: (UUID) -> Void
    let menu: (UUID) -> AnyView
    @State private var hover = HomeCardHover()
    @Environment(\.colorSchemeContrast) private var contrast
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        CoverCell(card: card, isSelected: isFocused, isEmphasized: true,
                  showsDoneStatus: false, showsProgress: showsProgress) { buttons }
            .contentShape(.rect)
            // VoiceOver: pressing does what a click does; the buttons that show
            // on hover, and the video's page, are actions, never out of reach.
            .accessibilityAction { open(card.id) }
            .accessibilityActions {
                if canPlay {
                    Button(localizer.t(L.Library.play)) { play(card.id) }
                }
                if card.link == nil, card.showsWatchedProgress {
                    Button(localizer.t(L.Library.playFromBeginning)) { playFromBeginning(card.id) }
                }
                if card.link == nil {
                    Button(localizer.t(L.Library.viewDetails)) { showDetail(card.id) }
                }
            }
            .onTapGesture { open(card.id) }
            // A light highlight on hover, no zoom or shadow: that is tvOS's.
            .background {
                RoundedRectangle(cornerRadius: Radius.coverRing, style: .continuous)
                    .fill(Color.primary.opacity(hover.isPointerInside ? (contrast == .increased ? 0.12 : 0.06) : 0))
                    .padding(-Spacing.xs)
            }
            .onHover { hover.pointer(inside: $0) }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                hover.menuBegan()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                hover.menuEnded()
            }
            .contextMenu { menu(card.id) }
    }

    /// Play on the left, "…" on the right, on the cover's bottom edge and above
    /// its watched line or task bar, clear of the pin at its top. While the
    /// "…" menu is open the pointer counts as gone; the buttons stay, or the
    /// menu would close the moment it opened.
    @ViewBuilder
    private var buttons: some View {
        if hover.showsButtons, card.link == nil {
            HStack(spacing: 0) {
                if canPlay {
                    RoundGlassButton(
                        title: localizer.t(L.Library.play), systemImage: "play.fill",
                        diameter: HeroButtonMetrics.cardButtonDiameter
                    ) { play(card.id) }
                }
                Spacer(minLength: 0)
                MoreMenuButton(
                    title: localizer.t(L.Models.moreActions), diameter: HeroButtonMetrics.cardButtonDiameter
                ) { menu(card.id) }
            }
        }
    }

    /// A finished video with no task on it; anything else plays from its page.
    private var canPlay: Bool {
        card.link == nil && card.activity == nil && card.status.isComplete
    }
}
