import Foundation

/// The library has its own read lifecycle; a healthy connection is not a snapshot.
public struct LibraryLoadState: Sendable {
    public enum Phase: Equatable, Sendable { case idle, loading, failed, loaded, stale }
    public enum Trigger: Sendable {
        case connected, user, revision(String), followingFailure(String)
        case processing(receipt: ContinuousClock.Instant?, revision: String? = nil)
    }
    public struct Completion: Sendable {
        public let nextRevision: String?
    }

    private struct Flight: Sendable {
        let id: UUID
        let revision: String?
        let canFollowFailure: Bool
        let isProcessingRetry: Bool
    }

    public private(set) var phase: Phase = .idle
    public var isReading: Bool { flight != nil }
    private var cachedRevision: String?
    private var flight: Flight?
    private var pendingRevision: String?
    private var processingRetryAfter: ContinuousClock.Instant?

    public init() {}

    public mutating func reset(cachedRevision: String?) {
        flight = nil
        pendingRevision = nil
        processingRetryAfter = nil
        self.cachedRevision = cachedRevision
        phase = cachedRevision == nil ? .idle : .loaded
    }

    public mutating func begin(_ trigger: Trigger) -> UUID? {
        if case let .revision(revision) = trigger, flight != nil {
            // Record the latest event even if it returns to the cached value.
            pendingRevision = revision
            return nil
        }
        guard flight == nil else { return nil }
        let revision: String?
        let canFollowFailure: Bool
        var isProcessingRetry = false
        switch trigger {
        case .connected, .user:
            revision = nil
            canFollowFailure = true
        case let .processing(receipt, target):
            // A check can cover an unchanged revision. After a failure, even
            // work queued during the read must wait for a new moving frame.
            if phase == .failed || phase == .stale {
                guard let receipt, let processingRetryAfter, receipt > processingRetryAfter else { return nil }
                isProcessingRetry = true
            }
            // A repeat of this notice during the retry is not a new update.
            revision = target
            canFollowFailure = true
        case let .revision(value):
            // A revision notice alone cannot retry a failed first load.
            guard phase != .failed, value != cachedRevision else { return nil }
            revision = value
            canFollowFailure = true
        case let .followingFailure(value):
            guard phase == .stale, value != cachedRevision else { return nil }
            revision = value
            canFollowFailure = false
        }
        let id = UUID()
        flight = Flight(id: id, revision: revision, canFollowFailure: canFollowFailure,
                        isProcessingRetry: isProcessingRetry)
        if cachedRevision == nil { phase = .loading }
        return id
    }

    /// A non-nil revision means a valid snapshot, even if it contains no items.
    /// A superseded read cannot affect either the phase or the new flight.
    public mutating func complete(_ id: UUID, revision: String?,
                                  retryAfter: ContinuousClock.Instant? = nil) -> Completion? {
        guard let flight, flight.id == id else { return nil }
        self.flight = nil
        processingRetryAfter = revision == nil && !flight.isProcessingRetry ? retryAfter : nil
        let pending = pendingRevision
        pendingRevision = nil
        if let revision {
            cachedRevision = revision
            phase = .loaded
            return Completion(nextRevision: pending == revision ? nil : pending)
        }
        guard let cachedRevision else {
            phase = .failed
            return Completion(nextRevision: nil)
        }
        phase = .stale
        // A distinct update observed during a failed request should not be
        // lost just because the host may not announce it twice. Give it one
        // read, not an endless automatic retry chain on failure.
        let next = flight.canFollowFailure && pending != cachedRevision && pending != flight.revision ? pending : nil
        return Completion(nextRevision: next)
    }
}
