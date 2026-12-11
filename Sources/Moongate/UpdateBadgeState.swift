/// Whether an update is waiting for the person, as reported by Sparkle.
///
/// Only a found update turns the badge on. A failed check proves nothing, so it
/// changes nothing; a failed or cancelled install leaves the update available.
enum UpdateBadgeState: Equatable {
    case none
    case available
    case installing

    enum Event {
        case foundUpdate
        case noUpdateFound
        case skipped
        case installChosen
        /// The check, download or installation ended early.
        case aborted
    }

    var showsBadge: Bool { self == .available }

    mutating func apply(_ event: Event) {
        switch event {
        case .foundUpdate:
            self = .available
        case .noUpdateFound, .skipped:
            self = .none
        case .installChosen:
            self = .installing
        case .aborted:
            if self == .installing { self = .available }
        }
    }
}
