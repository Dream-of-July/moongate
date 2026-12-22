import AppKit
import MoongateCore
import SwiftUI

/// The same videos as a table, with the grid's selection, keys and order.
struct CoverList: View {
    @Bindable var browse: BrowseModel
    let remove: () -> Void
    let paste: () -> Void
    let menu: (Set<UUID>) -> AnyView
    /// Links still being added, shown before the videos. They are not
    /// videos yet, so they are never part of the selection.
    var pending: [ItemCard] = []
    /// Which pending rows are selected; kept apart from the videos'.
    var pendingSelection: Binding<Set<UUID>> = .constant([])
    /// Opens a pending row; false when the id is not one of them.
    var openPending: (UUID) -> Bool = { _ in false }
    /// What the library search found in each video's subtitles.
    var matches: [UUID: SubtitleSearchMatch] = [:]
    @EnvironmentObject private var localizer: Localizer
    @State private var typing = TypeSelection()
    /// Quick Look, the same as the grid's.
    @State private var preview = QuickLookPreview()

    var body: some View {
        ScrollViewReader { proxy in
            table
                .onKeyPress(phases: .down) { press in handle(press, scroll: proxy) }
        }
        // The table is not a view of ours, so the preview answers the panel from behind
        // the window instead.
        .background { QuickLookPreviewHost(preview: preview) }
        .onChange(of: browse.selection) { preview.refresh(previewURLs) }
        .onAppear { browse.quickLook.toggle = { preview.toggle(previewURLs) } }
    }

    /// The selected videos' files, in the order the list shows them. Links still being
    /// added have none.
    private var previewURLs: [URL] {
        Self.previewURLs(cards: browse.cards, selection: browse.selection, fileURL: browse.fileURL(for:))
    }

    static func previewURLs(cards: [ItemCard], selection: Set<UUID>, fileURL: (UUID) -> URL?) -> [URL] {
        cards.filter { selection.contains($0.id) }.compactMap { fileURL($0.id) }
    }

    private var selection: Binding<Set<UUID>> {
        Binding(
            get: { browse.selection.union(pendingSelection.wrappedValue) },
            set: { ids in
                let pendingIDs = Set(pending.map(\.id))
                pendingSelection.wrappedValue = ids.intersection(pendingIDs)
                browse.selection = ids.subtracting(pendingIDs)
            }
        )
    }

    /// Clicking Title or Added sorts as the toolbar's Sort By does; clicking
    /// the sorted column again turns it around.
    private var sortOrder: Binding<[KeyPathComparator<ItemCard>]> {
        Binding(
            get: { BrowseModel.listSortOrder(for: browse.order, reversed: browse.orderReversed) },
            set: {
                guard let sort = BrowseModel.browseSort(for: $0) else { return }
                browse.order = sort.order
                browse.orderReversed = sort.reversed
            }
        )
    }

    private var table: some View {
        Table(of: ItemCard.self, selection: selection, sortOrder: sortOrder) {
            TableColumn(localizer.t(L.Library.columnTitle), sortUsing: BrowseModel.titleComparator) { card in
                HStack(spacing: Spacing.lg) {
                    Color.clear
                        .overlay {
                            VideoThumbnail(
                                url: card.coverURL, cornerRadius: 0, placeholderFont: .caption,
                                videoFileURL: card.videoFileURL, showsProgressWhileLoading: false
                            )
                        }
                        .frame(width: Thumbnail.rowWidth, height: Thumbnail.rowHeight)
                        .clipShape(.rect(cornerRadius: Radius.thumbnailRow, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        Text(card.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(card.linkHelp)
                        if let match = matches[card.id] {
                            SubtitleMatchButton(match: match) { browse.openSubtitleMatch(match) }
                        }
                    }
                    if card.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, Spacing.xxs)
                // The row's first cell says everything about the video, as the
                // grid's cover does.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(BrowseAccessibility.coverLabel(card))
                .accessibilityValue(BrowseAccessibility.coverValue(card, localizer: localizer))
                .accessibilityActions {
                    if let match = matches[card.id] {
                        Button(match.accessibilityLabel(localizer: localizer)) { browse.openSubtitleMatch(match) }
                    }
                }
            }
            .width(min: 220, ideal: 420)
            TableColumn(localizer.t(L.Library.columnStatus)) { card in
                if let activity = card.activity {
                    HStack(spacing: Spacing.md) {
                        ProgressView(value: activity.shownProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 72)
                            .accessibilityLabel(card.status.text)
                        Text(card.statusText(in: .listColumn))
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                } else if card.status.isComplete {
                    // Finished is the usual case: the column stays empty. What the
                    // video still has to say is in the inspector.
                    EmptyView()
                } else {
                    LibraryStatusLabel(status: card.status, text: card.statusText(in: .listColumn))
                        .help(card.failure?.message ?? card.note ?? "")
                }
            }
            .width(min: 120, ideal: 200)
            TableColumn(localizer.t(L.Library.columnSite)) { card in
                Text(card.site).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 120)
            TableColumn(localizer.t(L.Library.columnAdded), sortUsing: BrowseModel.addedComparator) { card in
                // The same date the grid shows under a cover.
                Text(card.addedAt.formatted(date: .abbreviated, time: .omitted))
                    .foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 110)
        } rows: {
            ForEach(pending + browse.cards) { card in
                // Dragging selected rows out gives their files; rows without
                // one, or still being worked on, give nothing.
                TableRow(card).itemProvider {
                    browse.dragFileURL(for: card.id).map { NSItemProvider(object: $0 as NSURL) }
                }
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            menu(ids)
        } primaryAction: { ids in
            // Return and double-click.
            if ids.count == 1, let id = ids.first {
                if !openPending(id) { browse.activate(id) }
            } else {
                NSSound.beep()
            }
        }
        .onDeleteCommand(perform: remove)
        .onPasteCommand(of: [.url, .utf8PlainText, .plainText]) { _ in paste() }
        .accessibilityLabel(localizer.t(L.Library.title))
    }

    /// Command-Down Arrow opens, Command-Delete removes, letters search the
    /// titles and Space opens Quick Look, as in the grid.
    private func handle(_ press: KeyPress, scroll proxy: ScrollViewProxy) -> KeyPress.Result {
        let modifiers = press.modifiers.intersection([.command, .option, .control, .shift])
        if modifiers == .command {
            switch press.key {
            case .downArrow:
                if !browse.openSelection() { NSSound.beep() }
                return .handled
            case .delete:
                remove()
                return .handled
            default:
                return .ignored
            }
        }
        if modifiers == .option, press.key == .return {
            if browse.selection.count == 1, let id = browse.selection.first, let match = matches[id] {
                browse.openSubtitleMatch(match)
            } else {
                NSSound.beep()
            }
            return .handled
        }
        guard modifiers.isEmpty || modifiers == .shift else { return .ignored }
        let now = Date()
        guard TypeSelection.isSearchable(press.characters, continuing: typing.isTyping(at: now)) else {
            typing.reset()
            // A space opens Quick Look unless a search is still being typed.
            guard Self.opensPreview(characters: press.characters, modifiers: modifiers) else { return .ignored }
            preview.toggle(previewURLs)
            return .handled
        }
        if browse.selectTitle(matching: typing.type(press.characters, at: now)), let id = browse.selection.first {
            proxy.scrollTo(id)
        }
        return .handled
    }

    /// A plain Space, the key the grid opens Quick Look with.
    static func opensPreview(characters: String, modifiers: EventModifiers) -> Bool {
        modifiers.isEmpty && characters == " "
    }
}
