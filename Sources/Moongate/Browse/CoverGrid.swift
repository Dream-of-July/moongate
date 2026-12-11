import AppKit
import QuickLookUI
import MoongateCore
import SwiftUI

/// The cover grid. `NSCollectionView` brings Finder's selection by click,
/// Command, Shift, marquee and arrow keys, and dragging several files out.
struct CoverGrid: NSViewRepresentable {
    let cards: [ItemCard]
    @Binding var selection: Set<UUID>
    /// The narrowest a cover may be; Command-Plus and Command-Minus change it.
    var minimumWidth: CGFloat = CoverCell.minimumWidth
    let open: (UUID) -> Void
    let remove: () -> Void
    let paste: () -> Void
    /// Files for Quick Look.
    let fileURL: (UUID) -> URL?
    /// The file a cover gives when dragged out, or nil.
    let dragURL: (UUID) -> URL?
    /// Selects the first title that starts with the search; false if none does.
    let selectTitle: (String) -> Bool
    /// Command-Plus and Command-Minus while the grid has the keyboard, for as
    /// long as no menu command answers them first. False at the end of the
    /// range.
    let resizeCovers: (_ larger: Bool) -> Bool
    /// The menu for the clicked items, or for the empty background.
    let menu: (Set<UUID>) -> NSMenu
    let localizer: Localizer
    let accessibilityTitle: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let collection = CoverCollectionView()
        collection.collectionViewLayout = CoverLayout()
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.backgroundColors = [.clear]
        collection.register(CoverItem.self, forItemWithIdentifier: CoverItem.identifier)
        collection.setDraggingSourceOperationMask(.copy, forLocal: false)
        collection.setDraggingSourceOperationMask([], forLocal: true)
        collection.setAccessibilityLabel(accessibilityTitle)

        let scroll = NSScrollView()
        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        context.coordinator.attach(collection)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(to: self)
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDelegate {
        private var grid: CoverGrid
        private weak var collection: CoverCollectionView?
        private var source: NSCollectionViewDiffableDataSource<Int, UUID>?
        private var cards: [UUID: ItemCard] = [:]
        private var isApplyingSelection = false
        private var typing = TypeSelection()

        init(_ grid: CoverGrid) { self.grid = grid }

        func attach(_ collection: CoverCollectionView) {
            self.collection = collection
            let localizer = grid.localizer
            source = NSCollectionViewDiffableDataSource(collectionView: collection) { [weak self] view, path, id in
                let item = view.makeItem(withIdentifier: CoverItem.identifier, for: path)
                if let item = item as? CoverItem, let card = self?.cards[id] {
                    item.show(card, localizer: localizer)
                }
                return item
            }
            collection.delegate = self
            collection.actions = self
            update(to: grid)
        }

        func update(to grid: CoverGrid) {
            let previous = cards
            self.grid = grid
            cards = Dictionary(uniqueKeysWithValues: grid.cards.map { ($0.id, $0) })
            guard let source, let collection else { return }

            if let layout = collection.collectionViewLayout as? CoverLayout,
               layout.minimumItemWidth != grid.minimumWidth {
                layout.minimumItemWidth = grid.minimumWidth
                layout.invalidateLayout()
            }

            let ids = grid.cards.map(\.id)
            if source.snapshot().itemIdentifiers != ids {
                var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
                snapshot.appendSections([0])
                snapshot.appendItems(ids)
                let animates = !previous.isEmpty && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                isApplyingSelection = true
                source.apply(snapshot, animatingDifferences: animates)
                isApplyingSelection = false
            }
            for case let item as CoverItem in collection.visibleItems() {
                guard let path = collection.indexPath(for: item), let id = source.itemIdentifier(for: path),
                      let card = cards[id] else { continue }
                item.show(card, localizer: grid.localizer)
            }
            applySelection()
        }

        private func applySelection() {
            guard let collection, let source else { return }
            let wanted = Set(grid.selection.compactMap { source.indexPath(for: $0) })
            guard collection.selectionIndexPaths != wanted else { return }
            isApplyingSelection = true
            collection.selectionIndexPaths = wanted
            isApplyingSelection = false
            collection.refreshPreview()
            if wanted.count == 1, let only = wanted.first,
               let frame = collection.layoutAttributesForItem(at: only)?.frame,
               !collection.visibleRect.intersects(frame) {
                collection.scrollToItems(at: wanted, scrollPosition: .nearestHorizontalEdge)
            }
        }

        private func selectionChanged() {
            guard !isApplyingSelection, let collection, let source else { return }
            let ids = Set(collection.selectionIndexPaths.compactMap { source.itemIdentifier(for: $0) })
            if grid.selection != ids { grid.selection = ids }
            collection.refreshPreview()
        }

        func collectionView(_ view: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) { selectionChanged() }
        func collectionView(_ view: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) { selectionChanged() }

        // MARK: Dragging files out

        func collectionView(
            _ view: NSCollectionView, canDragItemsAt paths: Set<IndexPath>, with event: NSEvent
        ) -> Bool {
            paths.contains { url(at: $0) != nil }
        }

        func collectionView(
            _ view: NSCollectionView, pasteboardWriterForItemAt path: IndexPath
        ) -> (any NSPasteboardWriting)? {
            url(at: path) as NSURL?
        }

        /// Items without a file, or still being worked on, stay behind.
        private func url(at path: IndexPath) -> URL? {
            source?.itemIdentifier(for: path).flatMap(grid.dragURL)
        }
    }
}

extension CoverGrid.Coordinator: CoverCollectionActions {
    func openItem(at path: IndexPath) {
        if let id = source?.itemIdentifier(for: path) { grid.open(id) }
    }

    func openSelection() {
        guard grid.selection.count == 1, let id = grid.selection.first else { return NSSound.beep() }
        grid.open(id)
    }

    func typeSelect(_ characters: String) -> Bool {
        let now = Date()
        guard TypeSelection.isSearchable(characters, continuing: typing.isTyping(at: now)) else { return false }
        _ = grid.selectTitle(typing.type(characters, at: now))
        return true
    }

    func cancelTypeSelect() { typing.reset() }

    func resizeCovers(larger: Bool) {
        if !grid.resizeCovers(larger) { NSSound.beep() }
    }

    func removeSelection() { grid.remove() }

    func pasteLinks() { grid.paste() }

    func menu(forItemAt path: IndexPath?) -> NSMenu {
        guard let path, let id = source?.itemIdentifier(for: path) else { return grid.menu([]) }
        // As in Finder: a click outside the selection is about that item only.
        if !grid.selection.contains(id) {
            collection?.selectionIndexPaths = [path]
            grid.selection = [id]
            return grid.menu([id])
        }
        return grid.menu(grid.selection)
    }

    var previewURLs: [URL] {
        grid.cards.filter { grid.selection.contains($0.id) }.compactMap { grid.fileURL($0.id) }
    }
}

/// As many columns as fit, stretched to fill the row, so the gaps stay even at
/// every window width.
final class CoverLayout: NSCollectionViewFlowLayout {
    /// The narrowest a cover may be before a row holds one column fewer.
    var minimumItemWidth = CoverCell.minimumWidth

    override init() {
        super.init()
        minimumInteritemSpacing = Spacing.xxl
        minimumLineSpacing = Spacing.xl
        sectionInset = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func prepare() {
        if let scroll = collectionView?.enclosingScrollView {
            let insets = scroll.contentInsets
            itemSize = Self.itemSize(
                forWidth: scroll.contentView.bounds.width - insets.left - insets.right
                    - sectionInset.left - sectionInset.right,
                spacing: minimumInteritemSpacing,
                minimumWidth: minimumItemWidth
            )
        }
        super.prepare()
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        newBounds.width != collectionView?.bounds.width || super.shouldInvalidateLayout(forBoundsChange: newBounds)
    }

    static func itemSize(
        forWidth available: CGFloat, spacing: CGFloat, minimumWidth: CGFloat = CoverCell.minimumWidth
    ) -> NSSize {
        let columns = max(1, ((available + spacing) / (minimumWidth + spacing)).rounded(.down))
        let width = max(minimumWidth, ((available - spacing * (columns - 1)) / columns).rounded(.down))
        return NSSize(width: width, height: CoverCell.height(forWidth: width))
    }
}

@MainActor
protocol CoverCollectionActions: AnyObject {
    func openItem(at path: IndexPath)
    func openSelection()
    /// Handles typed characters as a search; false when they are not one.
    func typeSelect(_ characters: String) -> Bool
    func cancelTypeSelect()
    func resizeCovers(larger: Bool)
    func removeSelection()
    func pasteLinks()
    func menu(forItemAt path: IndexPath?) -> NSMenu
    var previewURLs: [URL] { get }
}

/// Adds what `NSCollectionView` leaves out: Return, Command-Down Arrow and
/// double-click, Space for Quick Look, Delete and Command-Delete, type to
/// select, Paste and the context menu.
final class CoverCollectionView: NSCollectionView, QLPreviewPanelDataSource {
    weak var actions: CoverCollectionActions?
    private var previewed: [URL] = []

    override func mouseDown(with event: NSEvent) {
        actions?.cancelTypeSelect()
        super.mouseDown(with: event)
        guard event.clickCount == 2,
              let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return }
        actions?.openItem(at: path)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        return actions?.menu(forItemAt: indexPathForItem(at: convert(event.locationInWindow, from: nil)))
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (modifiers, event.specialKey) {
        case ([], .carriageReturn?), ([], .enter?), (.command, .downArrow?):
            // A held key opens or removes once, not again with every repeat.
            if !event.isARepeat { actions?.openSelection() }
        case ([], .delete?), ([], .deleteForward?), ([], .backspace?), (.command, .delete?), (.command, .backspace?):
            if !event.isARepeat { actions?.removeSelection() }
        case (.command, nil) where ["=", "+"].contains(event.charactersIgnoringModifiers),
             ([.command, .shift], nil) where event.charactersIgnoringModifiers == "+":
            actions?.resizeCovers(larger: true)
        case (.command, nil) where event.charactersIgnoringModifiers == "-":
            actions?.resizeCovers(larger: false)
        case ([], nil), (.shift, nil):
            // Letters search the titles; a space opens Quick Look unless a
            // search is still being typed.
            if let characters = event.characters, actions?.typeSelect(characters) == true { return }
            if modifiers.isEmpty, event.charactersIgnoringModifiers == " " { return togglePreview() }
            super.keyDown(with: event)
        default:
            actions?.cancelTypeSelect()
            super.keyDown(with: event)
        }
    }

    @objc func paste(_ sender: Any?) { actions?.pasteLinks() }

    override func becomeFirstResponder() -> Bool {
        defer { refreshEmphasis() }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        // The window changes its first responder after this returns.
        DispatchQueue.main.async { [weak self] in self?.refreshEmphasis() }
        return resigned
    }

    private func refreshEmphasis() {
        for case let item as CoverItem in visibleItems() { item.refresh() }
    }

    // MARK: Quick Look

    private func togglePreview() {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible, panel.dataSource === self {
            panel.orderOut(nil)
            return
        }
        previewed = actions?.previewURLs ?? []
        guard !previewed.isEmpty else { return NSSound.beep() }
        panel.makeKeyAndOrderFront(nil)
    }

    /// An open preview shows the selection, as in Finder.
    func refreshPreview() {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
              panel.isVisible, panel.dataSource === self else { return }
        let urls = actions?.previewURLs ?? []
        guard !urls.isEmpty, urls != previewed else { return }
        previewed = urls
        panel.reloadData()
    }

    /// The panel belongs to the app, so it would outlive the grid it shows.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil, QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(), panel.dataSource === self else { return }
        panel.orderOut(nil)
        panel.dataSource = nil
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.reloadData()
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewed.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewed[index] as NSURL
    }
}

/// Hosts one `CoverCell`.
final class CoverItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("cover")
    private var card: ItemCard?
    private var localizer: Localizer?
    private var shown: (card: ItemCard, isSelected: Bool, isEmphasized: Bool)?

    override func loadView() { view = CoverItemView() }

    override var isSelected: Bool { didSet { refresh() } }

    override var highlightState: NSCollectionViewItem.HighlightState { didSet { refresh() } }

    func show(_ card: ItemCard, localizer: Localizer) {
        self.card = card
        self.localizer = localizer
        refresh()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        card = nil
    }

    func refresh() {
        guard let card, let localizer else { return }
        let looksSelected = isSelected ? highlightState != .forDeselection : highlightState == .forSelection
        let isEmphasized = collectionView.map { $0.window?.firstResponder === $0 } ?? false
        if let shown, shown == (card, looksSelected, isEmphasized) { return }
        shown = (card, looksSelected, isEmphasized)
        // The SwiftUI cell is hidden from VoiceOver; the item speaks for it.
        view.setAccessibilityLabel(BrowseAccessibility.coverLabel(card))
        view.setAccessibilityValue(BrowseAccessibility.coverValue(card, localizer: localizer))
        view.setAccessibilitySelected(looksSelected)
        let cell = AnyView(
            CoverCell(card: card, isSelected: looksSelected, isEmphasized: isEmphasized)
                .environmentObject(localizer)
        )
        if let host = view.subviews.first as? CoverHostingView {
            host.rootView = cell
        } else {
            let host = CoverHostingView(rootView: cell)
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.frame = view.bounds
            host.autoresizingMask = [.width, .height]
            view.addSubview(host)
        }
    }
}

/// One cover as VoiceOver finds it: a button with the title, where the video
/// stands, and whether it is selected. Pressing it opens the video, as a
/// double-click does.
final class CoverItemView: NSView {
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }

    override func accessibilityPerformPress() -> Bool {
        guard let collection = enclosingCollectionView,
              let item = collection.visibleItems().first(where: { $0.view === self }),
              let path = collection.indexPath(for: item) else { return false }
        collection.actions?.openItem(at: path)
        return true
    }

    private var enclosingCollectionView: CoverCollectionView? {
        var view = superview
        while let current = view {
            if let collection = current as? CoverCollectionView { return collection }
            view = current.superview
        }
        return nil
    }
}

/// Lets the collection view handle every click, drag and menu, and leaves
/// VoiceOver to the item around it.
private final class CoverHostingView: NSHostingView<AnyView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
}
