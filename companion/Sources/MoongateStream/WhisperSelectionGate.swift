import Foundation

/// Selection intent is checked separately from the transfer's ownership.
/// Files may still finish downloading after a language or model change.
public struct WhisperSelectionGate: Sendable {
    public struct Ticket: Equatable, Sendable {
        fileprivate let revision: UUID
        fileprivate let language: String
        fileprivate let preference: String
    }

    private var revision = UUID()

    public init() {}

    public mutating func selectionChanged() { revision = UUID() }

    public func ticket(language: String, preference: String) -> Ticket {
        Ticket(revision: revision, language: language, preference: preference)
    }

    public func owns(_ ticket: Ticket, language: String, preference: String) -> Bool {
        ticket == self.ticket(language: language, preference: preference)
    }

    /// Transcription can carry forward an authorized transfer after its own
    /// preference write, but that write must not issue a new revision.
    public func committing(
        _ ticket: Ticket, language: String, preference: String, selecting newPreference: String
    ) -> Ticket? {
        guard owns(ticket, language: language, preference: preference) else { return nil }
        return Ticket(revision: ticket.revision, language: ticket.language, preference: newPreference)
    }
}
