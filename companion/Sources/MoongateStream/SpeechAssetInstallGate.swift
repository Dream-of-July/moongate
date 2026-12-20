import Foundation

/// Identifies the user-tapped system speech asset operation across Settings tasks.
public struct SpeechAssetInstallGate: Sendable {
    public struct Ticket: Equatable, Sendable {
        public let id: UUID
        public let language: String

        fileprivate init(language: String) {
            self.id = UUID()
            self.language = language
        }
    }

    public private(set) var ticket: Ticket?
    private var claimed = false

    public init() {}

    @discardableResult
    public mutating func begin(language: String) -> Ticket? {
        guard ticket == nil, !language.isEmpty else { return nil }
        let next = Ticket(language: language)
        ticket = next
        return next
    }

    public mutating func claim(_ candidate: Ticket, language: String, cancelled: Bool) -> Bool {
        guard ticket == candidate, !claimed else { return false }
        guard !cancelled, candidate.language == language else {
            revoke()
            return false
        }
        claimed = true
        return true
    }

    public func owns(_ candidate: Ticket, language: String, cancelled: Bool) -> Bool {
        !cancelled && claimed && ticket == candidate && candidate.language == language
    }

    public mutating func finish(_ candidate: Ticket) {
        if claimed && ticket == candidate { revoke() }
    }

    public mutating func revoke() {
        ticket = nil
        claimed = false
    }
}
