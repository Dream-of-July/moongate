import Foundation

/// What a completion notification carries so that a click can lead back to the video.
struct CompletionNotificationPayload: Equatable, Sendable {
    private static let libraryItemIDKey = "moongate.libraryItemID"

    let libraryItemID: UUID

    init(libraryItemID: UUID) {
        self.libraryItemID = libraryItemID
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let rawID = userInfo[Self.libraryItemIDKey] as? String,
              let id = UUID(uuidString: rawID) else { return nil }
        libraryItemID = id
    }

    var userInfo: [AnyHashable: Any] {
        [Self.libraryItemIDKey: libraryItemID.uuidString]
    }
}
