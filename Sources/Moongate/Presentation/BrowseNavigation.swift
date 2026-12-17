import Foundation

/// A page pushed over the library or the home page. Videos play in their
/// own window (`PlayerWindowModel`), not on a page of this one.
enum BrowseRoute: Hashable {
    /// One video's own page: its picture, Play and what it needs.
    case detail
}

/// Where the main window's navigation stands: the page pushed over the
/// library, and the video it is about.
///
/// The route carries no video. Showing another video on a page that is open
/// changes its id only: a navigation stack whose path is replaced while a
/// page is open does not go back any more.
struct BrowseNavigation: Equatable {
    /// Bound to the navigation stack, whose Back button shortens it.
    var path: [BrowseRoute] = []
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

    /// A video's page from the library or the home page. On a video's page
    /// already, that page shows the other video.
    mutating func showDetail(_ id: UUID) {
        detailItemID = id
        if path != [.detail] { path = [.detail] }
    }

    /// One page back: the video's page to where it was opened from.
    mutating func goBack() {
        guard !path.isEmpty else { return }
        path.removeLast()
    }

    /// Back to the library, whatever is open.
    mutating func close() {
        path = []
    }

    /// The page of a video that has left the library closes.
    mutating func closePages(keeping exists: (UUID) -> Bool) {
        if path.contains(.detail), let id = detailItemID, !exists(id) {
            path = []
        }
    }
}
