import AppKit
import Foundation
import MoongateCore
import SwiftUI

/// The cover sizes that Command-Plus and Command-Minus step through,
/// smallest first. A step sets the narrowest a cover may be; the grid then
/// stretches the covers to fill each row.
enum CoverSize {
    static let minimumWidths: [CGFloat] = [160, 184, 208, 248, 300]
    /// The size the grid had before it could be changed.
    static let defaultStep = 2
    static let defaultsKey = "browse.coverSize"

    static var largestStep: Int { minimumWidths.count - 1 }

    static func clamped(_ step: Int) -> Int { min(max(step, 0), largestStep) }

    static func minimumWidth(step: Int) -> CGFloat { minimumWidths[clamped(step)] }

    /// The saved step; a value from another version is brought into range.
    static func savedStep(in defaults: UserDefaults) -> Int {
        guard defaults.object(forKey: defaultsKey) != nil else { return defaultStep }
        return clamped(defaults.integer(forKey: defaultsKey))
    }

    static func save(_ step: Int, in defaults: UserDefaults) {
        defaults.set(clamped(step), forKey: defaultsKey)
    }
}

/// Finder's type to select: letters typed in quick succession make one
/// search; a pause starts a new one.
struct TypeSelection {
    private(set) var text = ""
    private var lastTyped: Date?
    let timeout: TimeInterval

    /// As long as the system waits before repeating a held key, and never
    /// less than a second.
    static var systemTimeout: TimeInterval { max(1, NSEvent.keyRepeatDelay * 2) }

    init(timeout: TimeInterval = TypeSelection.systemTimeout) {
        self.timeout = timeout
    }

    /// Whether a search is still running, so that a space belongs to it
    /// instead of opening Quick Look.
    func isTyping(at time: Date) -> Bool {
        guard let lastTyped, !text.isEmpty else { return false }
        return time.timeIntervalSince(lastTyped) < timeout
    }

    /// Adds what was typed and returns the whole search.
    mutating func type(_ characters: String, at time: Date) -> String {
        if !isTyping(at: time) { text = "" }
        text += characters
        lastTyped = time
        return text
    }

    mutating func reset() {
        text = ""
        lastTyped = nil
    }

    /// The first item, in the order shown, whose title starts with the
    /// search, ignoring case, accents and width. Typing one letter again and
    /// again goes on to the next title with that letter, as in Finder.
    static func match(_ search: String, in items: [(id: UUID, title: String)], current: UUID?) -> UUID? {
        guard !search.isEmpty else { return nil }
        if let first = items.first(where: { startsWith($0.title, search) }) { return first.id }
        guard let letter = search.first, search.count > 1, search.allSatisfy({ $0 == letter }) else { return nil }
        let prefix = String(letter)
        let matches = items.filter { startsWith($0.title, prefix) }
        guard !matches.isEmpty else { return nil }
        guard let current, let index = matches.firstIndex(where: { $0.id == current }) else {
            return matches.first?.id
        }
        return matches[(index + 1) % matches.count].id
    }

    private static func startsWith(_ title: String, _ search: String) -> Bool {
        let trimmed = title.drop { $0.isWhitespace }
        return trimmed.range(
            of: search, options: [.anchored, .caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        ) != nil
    }

    /// Typed characters that may start or continue a search. Space only
    /// continues one.
    static func isSearchable(_ characters: String, continuing: Bool) -> Bool {
        guard !characters.isEmpty else { return false }
        if characters == " " { return continuing }
        return characters.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
                && !(0xF700...0xF8FF).contains($0.value) // function and arrow keys
        }
    }
}

// MARK: Grid

extension BrowseModel {
    // MARK: Cover size

    /// Saved like the layout, so the menu command and the grid read the same
    /// value.
    var coverSizeStep: Int {
        get {
            access(keyPath: \.coverSizeStep)
            return CoverSize.savedStep(in: defaults)
        }
        set {
            withMutation(keyPath: \.coverSizeStep) { CoverSize.save(newValue, in: defaults) }
        }
    }

    var coverMinimumWidth: CGFloat { CoverSize.minimumWidth(step: coverSizeStep) }
    var canEnlargeCovers: Bool { coverSizeStep < CoverSize.largestStep }
    var canShrinkCovers: Bool { coverSizeStep > 0 }

    /// One step larger. False when the covers are already at the largest.
    @discardableResult
    func enlargeCovers() -> Bool {
        guard canEnlargeCovers else { return false }
        coverSizeStep += 1
        return true
    }

    /// One step smaller. False when the covers are already at the smallest.
    @discardableResult
    func shrinkCovers() -> Bool {
        guard canShrinkCovers else { return false }
        coverSizeStep -= 1
        return true
    }

    // MARK: Open and remove

    /// Return and Command-Down Arrow. The player shows one video, so several
    /// selected videos open nothing.
    @discardableResult
    func openSelection() -> Bool {
        guard selection.count == 1, let id = selection.first else { return false }
        open(id)
        return true
    }

    /// What Delete and Command-Delete do with the selected videos.
    enum DeleteKeyRequest: Equatable {
        /// No video is selected.
        case nothing
        /// Every selected video is still being worked on; a notice says so.
        case busy
        /// Ask before these go, as Move to Trash in the menu does.
        case confirm([UUID])
    }

    /// The same videos Move to Trash in the menu acts on: those not being
    /// worked on, in the order the library shows them.
    static func deleteKeyRequest(_ actions: BrowseItemActions) -> DeleteKeyRequest {
        guard let entry = actions.entry(.moveToTrash) else { return .nothing }
        guard entry.isEnabled, !entry.targets.isEmpty else { return .busy }
        return .confirm(entry.targets)
    }

    /// Delete and Command-Delete: the selected videos are deleted after the
    /// Trash confirmation. Returns false when nothing was asked.
    @discardableResult
    func trashSelection(confirm: ([UUID]) -> Void) -> Bool {
        switch Self.deleteKeyRequest(itemActions(for: selection)) {
        case .nothing:
            return false
        case .busy:
            workspace.showToast(CoreL10n.t(L.Library.waitBeforeTrash), style: .warning)
            return false
        case .confirm(let ids):
            confirm(ids)
            return true
        }
    }

    // MARK: Dragging out

    /// The file a cover gives when it is dragged out: the downloaded video,
    /// or another file of it when the video is gone. A video that is still
    /// being worked on gives nothing.
    func dragFileURL(for id: UUID) -> URL? {
        Self.draggableFiles([id], in: cards, isBusy: { workspace.canCancelTask(for: $0) }, fileURL: fileURL(for:))
            .first
    }

    func dragFileURLs(for ids: Set<UUID>) -> [URL] {
        Self.draggableFiles(
            cards.map(\.id).filter(ids.contains), in: cards,
            isBusy: { workspace.canCancelTask(for: $0) }, fileURL: fileURL(for:)
        )
    }

    /// Items without a file, and items a task still works on, are left out.
    static func draggableFiles(
        _ ids: [UUID], in cards: [ItemCard], isBusy: (UUID) -> Bool, fileURL: (UUID) -> URL?
    ) -> [URL] {
        let byID = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { id in
            guard let card = byID[id], card.activity == nil, !isBusy(id) else { return nil }
            return fileURL(id)
        }
    }

    // MARK: List columns

    /// Titles sort as Finder sorts names; the newest addition comes first.
    static let titleComparator = KeyPathComparator(\ItemCard.title, comparator: String.StandardComparator.localizedStandard)
    static let addedComparator = KeyPathComparator(\ItemCard.addedAt, order: .reverse)

    /// The column the list shows as sorted, with its arrow. The library's
    /// own order has none.
    static func listSortOrder(for order: BrowseOrder, reversed: Bool = false) -> [KeyPathComparator<ItemCard>] {
        var comparator: KeyPathComparator<ItemCard>
        switch order {
        case .recent: return []
        case .added: comparator = addedComparator
        case .title: comparator = titleComparator
        }
        if reversed { comparator.order = comparator.order == .forward ? .reverse : .forward }
        return [comparator]
    }

    /// The order a click on a column asks for.
    static func browseOrder(for sortOrder: [KeyPathComparator<ItemCard>]) -> BrowseOrder? {
        browseSort(for: sortOrder)?.order
    }

    /// The order and direction a click on a column asks for. Clicking the
    /// sorted column again turns it around, as everywhere on the Mac.
    static func browseSort(for sortOrder: [KeyPathComparator<ItemCard>]) -> (order: BrowseOrder, reversed: Bool)? {
        guard let first = sortOrder.first else { return nil }
        switch first.keyPath {
        case \ItemCard.title: return (.title, first.order != titleComparator.order)
        case \ItemCard.addedAt: return (.added, first.order != addedComparator.order)
        default: return nil
        }
    }

    // MARK: Type to select

    /// Selects the first video whose title starts with the search. Returns
    /// false when none does, and the selection stays.
    @discardableResult
    func selectTitle(matching search: String) -> Bool {
        let current = selection.count == 1 ? selection.first : nil
        guard let id = TypeSelection.match(search, in: cards.map { ($0.id, $0.title) }, current: current) else {
            return false
        }
        selection = [id]
        return true
    }
}
