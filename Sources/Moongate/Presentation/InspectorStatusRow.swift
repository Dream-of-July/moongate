import Foundation

/// What the inspector's first rows say about where a video stands. A
/// finished video needs no status: its files and facts say it. One that
/// needs the person gets its reason and one fix, the card's own action;
/// playing or showing the file is not a fix.
enum InspectorStatusRow: Equatable {
    case hidden
    /// Finished, with something still to say (the note its card used to carry).
    case note(String)
    /// Working, waiting or stopped: the same words as the card.
    case progress(LibraryStatusLine, text: String)
    case problem(LibraryStatusLine, message: String, fix: LibraryWorkspaceModel.ItemAction?)

    /// `asksForSubtitleChoice`: the subtitle question below says it already.
    static func make(
        card: ItemCard,
        action: LibraryWorkspaceModel.ItemAction?,
        asksForSubtitleChoice: Bool
    ) -> InspectorStatusRow {
        if let failure = card.failure {
            let fix = action.flatMap { action -> LibraryWorkspaceModel.ItemAction? in
                switch action {
                case .play, .revealInFinder, .pause, .resume: return nil
                default: return action
                }
            }
            return .problem(card.status, message: failure.message, fix: fix)
        }
        if card.status.isComplete {
            return card.note.map(InspectorStatusRow.note) ?? .hidden
        }
        if asksForSubtitleChoice { return .hidden }
        return .progress(card.status, text: card.statusText(in: .listColumn))
    }
}
