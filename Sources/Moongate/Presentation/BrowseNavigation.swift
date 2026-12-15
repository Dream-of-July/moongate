import Foundation

/// A page pushed over the library or the home page.
enum BrowseRoute: Hashable {
    /// One video's own page: its picture, Play and what it needs.
    case detail
    /// The video playing on the whole page.
    case player
}

/// Where the main window's navigation stands: the pages pushed over the
/// library, and the video each of them is about.
///
/// The routes carry no video. Showing another video on a page that is open
/// changes its id only: a navigation stack whose path is replaced while a
/// page is open does not go back any more.
struct BrowseNavigation: Equatable {
    /// Bound to the navigation stack, whose Back button shortens it.
    var path: [BrowseRoute] = []
    /// Kept after going back, so a leaving page does not go blank.
    private(set) var detailItemID: UUID?
    private(set) var playerItemID: UUID?

    /// The page in front.
    var page: BrowsePage {
        switch path.last {
        case .detail?: return .detail
        case .player?: return .player
        case nil: return .library
        }
    }

    /// The video of the page in front; nil in the library.
    var openItemID: UUID? {
        switch path.last {
        case .detail?: return detailItemID
        case .player?: return playerItemID
        case nil: return nil
        }
    }

    /// The video the player shows while it is in front, for the window to
    /// bring back.
    var openPlayerItemID: UUID? { path.last == .player ? playerItemID : nil }

    /// The video page under the player, or in front, for the window to bring back.
    var openDetailItemID: UUID? { path.first == .detail ? detailItemID : nil }

    /// A video's page from the library or the home page. On a video's page
    /// already, that page shows the other video.
    mutating func showDetail(_ id: UUID) {
        detailItemID = id
        if path != [.detail] { path = [.detail] }
    }

    /// The player, over the video's page when that page is in front.
    /// Played from anywhere else, it is the one page over the library.
    mutating func showPlayer(_ id: UUID) {
        playerItemID = id
        switch path.last {
        case .player?: break
        case .detail?: path.append(.player)
        case nil: path = [.player]
        }
    }

    /// The player's Up Next: the next video plays in place, and going back
    /// reaches its own page when the player was opened over one.
    mutating func showNext(_ id: UUID) {
        guard path.last == .player else { return showPlayer(id) }
        playerItemID = id
        if path.first == .detail { detailItemID = id }
    }

    /// One page back: the player to the video's page it was opened from,
    /// the video's page to where it was opened from.
    mutating func goBack() {
        guard !path.isEmpty else { return }
        path.removeLast()
    }

    /// Back to the library, whatever is open.
    mutating func close() {
        path = []
    }

    /// Pages about a video that has left the library close.
    mutating func closePages(keeping exists: (UUID) -> Bool) {
        if path.contains(.detail), let id = detailItemID, !exists(id) {
            path = []
            return
        }
        if path.last == .player, let id = playerItemID, !exists(id) {
            path.removeLast()
        }
    }
}
