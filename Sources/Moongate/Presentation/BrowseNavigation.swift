import Foundation

/// A page pushed over the library or the home page. Videos play in their
/// own window (`PlayerWindowModel`), not on a page of this one.
enum BrowseRoute: Hashable {
    /// One video's own page: its picture, Play and what it needs.
    case detail
}

/// Ephemeral input provenance, never part of the window's saved state or
/// NavigationStack route identity. Only Home's collection Return can issue it.
struct HomeKeyboardReturnReceipt: Equatable {
    let id: UUID
    let target: HomeFocusTarget
}

/// Where the main window's navigation stands: the page pushed over the
/// library, and the video it is about.
///
/// The route carries no video. Showing another video on a page that is open
/// changes its id only: a navigation stack whose path is replaced while a
/// page is open does not go back any more.
struct BrowseNavigation: Equatable {
    /// Bound to the navigation stack, whose Back button shortens it.
    private(set) var path: [BrowseRoute] = []
    private var homeKeyboardReturn: HomeKeyboardReturnReceipt?
    /// Kept after going back, so a leaving page does not go blank.
    private(set) var detailItemID: UUID?

    /// The page in front.
    var page: BrowsePage {
        switch path.last {
        case .detail?: return .detail
        case nil: return .library
        }
    }

    /// The video of the page in front; nil in the library.
    var openItemID: UUID? {
        switch path.last {
        case .detail?: return detailItemID
        case nil: return nil
        }
    }

    /// The video's page in front, for the window to bring back.
    var openDetailItemID: UUID? { path.first == .detail ? detailItemID : nil }

    /// A video's page from the library or Home. Replacing an existing page
    /// keeps the native route alive but invalidates the old opening intent.
    mutating func showDetail(_ id: UUID, keyboardHomeTarget: HomeFocusTarget? = nil) {
        let opensFromRoot = path.isEmpty
        detailItemID = id
        if path != [.detail] { path = [.detail] }
        if opensFromRoot, let keyboardHomeTarget, keyboardHomeTarget.id == id {
            homeKeyboardReturn = HomeKeyboardReturnReceipt(id: UUID(), target: keyboardHomeTarget)
        } else {
            homeKeyboardReturn = nil
        }
    }

    /// Native NavigationStack Back writes the path. Other path changes are
    /// not the return of the exact detail page opened by the receipt.
    mutating func updateStackPath(_ newValue: [BrowseRoute]) {
        guard newValue != path else { return }
        let isBack = path == [.detail] && newValue.isEmpty
        if !isBack || homeKeyboardReturn?.target.id != detailItemID { invalidateHomeKeyboardReturn() }
        path = newValue
    }

    /// The window toolbar/system Back and Escape keep their normal route.
    mutating func goBack() {
        guard !path.isEmpty else { return }
        updateStackPath(Array(path.dropLast()))
    }

    var readyHomeKeyboardReturn: HomeKeyboardReturnReceipt? {
        path.isEmpty ? homeKeyboardReturn : nil
    }

    /// The render and the current stock projection must still agree on the
    /// exact card. Data can change before SwiftUI delivers a render callback.
    /// A late callback from another generation cannot spend a new receipt.
    mutating func takeHomeKeyboardReturn(
        id: UUID, renderedTarget: HomeFocusTarget?, currentHome: HomeFocusMap?
    ) -> HomeFocusTarget? {
        guard let receipt = readyHomeKeyboardReturn, receipt.id == id else { return nil }
        invalidateHomeKeyboardReturn()
        guard renderedTarget == receipt.target,
              currentHome?.keyboardTarget(receipt.target, ownsKeyboard: true) == receipt.target else { return nil }
        return receipt.target
    }

    mutating func invalidateHomeKeyboardReturn() {
        homeKeyboardReturn = nil
    }

    /// Destination/search/selection resets are not user Back.
    mutating func close() {
        invalidateHomeKeyboardReturn()
        path = []
    }

    /// The page of a video that has left the library closes.
    mutating func closePages(keeping exists: (UUID) -> Bool) {
        if path.contains(.detail), let id = detailItemID, !exists(id) {
            close()
        } else if let id = readyHomeKeyboardReturn?.target.id, !exists(id) {
            invalidateHomeKeyboardReturn()
        }
    }
}
