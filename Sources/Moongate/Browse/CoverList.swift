import MoongateCore
import SwiftUI

/// The same videos as a table.
struct CoverList: View {
    @Bindable var browse: BrowseModel
    let remove: () -> Void
    let paste: () -> Void
    let menu: (Set<UUID>) -> AnyView
    /// Links still being added, shown before the videos. They are not
    /// videos yet, so they are never part of the selection.
    var pending: [ItemCard] = []
    /// Opens a pending row; false when the id is not one of them.
    var openPending: (UUID) -> Bool = { _ in false }
    @EnvironmentObject private var localizer: Localizer

    private var selection: Binding<Set<UUID>> {
        Binding(
            get: { browse.selection },
            set: { ids in browse.selection = ids.subtracting(pending.map(\.id)) }
        )
    }

    var body: some View {
        Table(pending.isEmpty ? browse.cards : pending + browse.cards, selection: selection) {
            TableColumn(localizer.t(L.Library.columnTitle)) { card in
                HStack(spacing: Spacing.lg) {
                    Color.clear
                        .overlay { VideoThumbnail(url: card.coverURL, cornerRadius: 0, placeholderFont: .caption) }
                        .frame(width: 56, height: 32)
                        .clipShape(.rect(cornerRadius: Radius.thumbnailRow, style: .continuous))
                    Text(card.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if card.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(localizer.t(L.Library.alreadyPinned))
                    }
                }
                .padding(.vertical, Spacing.xxs)
                .draggableFile(browse.fileURL(for:), id: card.id)
            }
            .width(min: 220, ideal: 420)
            TableColumn(localizer.t(L.Library.columnStatus)) { card in
                if let activity = card.activity {
                    HStack(spacing: Spacing.md) {
                        ProgressView(value: activity.progress)
                            .progressViewStyle(.linear)
                            .frame(width: 72)
                        Text(activity.detail.isEmpty ? card.status.text : activity.detail)
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    LibraryStatusLabel(status: card.status)
                }
            }
            .width(min: 120, ideal: 200)
            TableColumn(localizer.t(L.Library.columnSite)) { card in
                Text(card.site).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 120)
            TableColumn(localizer.t(L.Library.columnAdded)) { card in
                Text(card.addedAt, format: .dateTime.year().month().day())
                    .foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 110)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            menu(ids)
        } primaryAction: { ids in
            if ids.count == 1, let id = ids.first, !openPending(id) { browse.open(id) }
        }
        .onDeleteCommand(perform: remove)
        .onPasteCommand(of: [.url, .utf8PlainText, .plainText]) { _ in paste() }
        .accessibilityLabel(localizer.t(L.Library.title))
    }
}

private extension View {
    /// Rows without a file on disk cannot be dragged.
    @ViewBuilder
    func draggableFile(_ url: (UUID) -> URL?, id: UUID) -> some View {
        if let url = url(id) { draggable(url) } else { self }
    }
}
