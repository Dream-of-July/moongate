import Foundation
import MoongateCore

/// The one state the library page shows when it has no cards, whatever the
/// reason. Nil while there is something to show, or before the library has
/// been read.
enum BrowseEmptyState: Equatable {
    case searching(String)
    case incompleteSearch
    /// The search matches nothing.
    case search(String)
    /// The sidebar choice matches nothing in a library that has videos.
    case filter(LibraryWorkspaceModel.SidebarDestination)
    /// The saved library could not be opened.
    case cannotOpen(LibraryWorkspaceModel.AccessProblem)
    /// The library has videos, but this version can read none of them.
    case unreadable(count: Int)
    /// First run: nothing downloaded yet.
    case emptyLibrary

    static func decide(
        isLoaded: Bool,
        hasCards: Bool,
        searchText: String,
        destination: LibraryWorkspaceModel.SidebarDestination,
        isLibraryEmpty: Bool,
        accessProblem: LibraryWorkspaceModel.AccessProblem?,
        unreadableItemCount: Int,
        subtitleSearchStatus: SubtitleSearchIndex.Status = .complete
    ) -> BrowseEmptyState? {
        guard isLoaded, !hasCards else { return nil }
        if isLibraryEmpty {
            if let accessProblem { return .cannotOpen(accessProblem) }
            if unreadableItemCount > 0 { return .unreadable(count: unreadableItemCount) }
        }
        let search = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty {
            switch subtitleSearchStatus {
            case .searching: return .searching(search)
            case .incomplete: return .incompleteSearch
            case .complete, .idle: return .search(search)
            }
        }
        if !isLibraryEmpty { return .filter(destination) }
        return .emptyLibrary
    }

    /// A search that finds nothing outside All offers the same search in all
    /// videos. The home page already searches all of them.
    static func offersSearchInAll(destination: LibraryWorkspaceModel.SidebarDestination) -> Bool {
        destination != .all && destination != .home
    }

    /// With real cards, keep the query results visible and put a partial
    /// subtitle failure in the notice bar instead of an empty-state overlay.
    static func showsIncompleteSearchNotice(hasCards: Bool, status: SubtitleSearchIndex.Status) -> Bool {
        hasCards && status == .incomplete
    }

    /// A sidebar choice other than All offers the way back to all videos.
    /// All itself can come up empty only while records are on their way.
    var offersShowAll: Bool {
        guard case .filter(let destination) = self else { return false }
        return destination != .all && destination != .home
    }
}
