import Foundation

/// Tracks the selected source language's local translation pack. A new source
/// selection and each explicit install use distinct identities, including A→B→A.
public struct TranslationPackInstallState: Sendable {
    public static let targetLanguage = "zh-Hans"

    public static func isRecentRecoveryCheck(_ checkedAt: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> Bool {
        let age = checkedAt.duration(to: now)
        return age >= .zero && age < .seconds(60)
    }

    public struct Scope: Equatable, Sendable {
        public let source: String
        private let id = UUID()

        fileprivate init(source: String) { self.source = source }
    }

    public struct Ticket: Equatable, Sendable {
        public let scope: Scope
        public let id = UUID()
        public let replaces: UUID?
        fileprivate let checkedAt: ContinuousClock.Instant?

        fileprivate init(scope: Scope, replacing: UUID?, checkedAt: ContinuousClock.Instant?) {
            self.scope = scope
            self.replaces = replacing
            self.checkedAt = checkedAt
        }
    }

    public enum Availability: Equatable, Sendable {
        case supported, installed, unsupported, unknown

        public var confirmsOutcome: Bool { self == .installed || self == .unsupported }
    }

    public enum Phase: Equatable, Sendable {
        case checking, downloadable, preparing, installed, unsupported, unknown, waiting, failed

        public var canInstall: Bool {
            self == .downloadable || self == .failed
        }
    }

    public enum Completion: Sendable {
        case availability(Availability)
        case unverifiedBeforeHandoff, failed, cancelled
    }

    private var selection: Scope?
    private var phase: Phase = .checking
    private var claimed = false
    public private(set) var request: Ticket?

    public init() {}

    @discardableResult
    public mutating func select(source: String) -> Scope? {
        if selection?.source == source { return selection }
        reset()
        guard !source.isEmpty, !source.hasPrefix("zh") else { return nil }
        let scope = Scope(source: source)
        selection = scope
        return scope
    }

    public func scope(for source: String) -> Scope? {
        selection?.source == source ? selection : nil
    }

    public func phase(for source: String) -> Phase {
        scope(for: source) != nil ? phase : .checking
    }

    public mutating func recordAvailability(_ availability: Availability, for scope: Scope, pending: Bool = false) {
        guard scope == selection, phase == .checking || phase == .waiting || phase == .unknown else { return }
        switch availability {
        case .supported: phase = pending ? .waiting : .downloadable
        case .installed: phase = .installed
        case .unsupported: phase = .unsupported
        case .unknown: phase = pending ? .waiting : .unknown
        }
    }

    public mutating func beginInstall(source: String, replacing: UUID? = nil,
                                      checkedAt: ContinuousClock.Instant? = nil) -> Ticket? {
        guard let selection, selection.source == source else { return nil }
        if replacing != nil {
            guard phase == .waiting, let checkedAt, Self.isRecentRecoveryCheck(checkedAt) else { return nil }
        } else {
            guard checkedAt == nil, phase.canInstall else { return nil }
        }
        let ticket = Ticket(scope: selection, replacing: replacing, checkedAt: checkedAt)
        request = ticket
        phase = .preparing
        claimed = false
        return ticket
    }

    public mutating func claim(_ ticket: Ticket) -> Bool {
        guard request == ticket, !claimed else { return false }
        claimed = true
        return true
    }

    public func owns(_ ticket: Ticket) -> Bool { claimed && request == ticket }

    public mutating func finishInstall(_ ticket: Ticket, with completion: Completion) {
        guard owns(ticket) else { return }
        request = nil
        claimed = false
        switch completion {
        case .availability(.installed): phase = .installed
        case .availability(.supported), .availability(.unknown): phase = .waiting
        case .availability(.unsupported): phase = .unsupported
        case .unverifiedBeforeHandoff: phase = .unknown
        case .failed: phase = .failed
        case .cancelled: phase = .downloadable
        }
    }

    public mutating func cancel(_ ticket: Ticket, pending: Bool = false) {
        guard request == ticket else { return }
        request = nil
        claimed = false
        phase = pending ? .waiting : .downloadable
    }

    public mutating func reset() { self = .init() }
}

/// In-memory evidence that the user already requested a specific system pair.
/// It is not a claim that the OS is downloading and is never saved to disk.
public struct TranslationPackPreparationHistory: Sendable {
    private struct Pair: Hashable, Sendable {
        let source: String
        let target = TranslationPackInstallState.targetLanguage
    }

    private struct Pending: Sendable {
        let attempt: UUID
        // A failed recovery cannot prove that the earlier attempt stopped.
        let earlier: UUID?
    }

    private var entries: [Pair: Pending] = [:]

    public init() {}

    public func pending(source: String) -> UUID? { entries[Pair(source: source)]?.attempt }

    public func allowsRecoveryCheck(_ ticket: TranslationPackInstallState.Ticket, now: ContinuousClock.Instant = .now) -> Bool {
        guard let prior = ticket.replaces, let checkedAt = ticket.checkedAt else { return false }
        return pending(source: ticket.scope.source) == prior
            && TranslationPackInstallState.isRecentRecoveryCheck(checkedAt, now: now)
    }

    public enum RecoveryDecision: Equatable, Sendable {
        case prepare, settle(TranslationPackInstallState.Availability), wait
    }

    public func recoveryDecision(_ ticket: TranslationPackInstallState.Ticket,
                                 readiness: TranslationPackInstallState.Availability,
                                 now: ContinuousClock.Instant = .now) -> RecoveryDecision {
        guard allowsRecoveryCheck(ticket, now: now) else { return .wait }
        if readiness.confirmsOutcome { return .settle(readiness) }
        return readiness == .supported ? .prepare : .wait
    }

    public mutating func start(_ ticket: TranslationPackInstallState.Ticket) -> Bool {
        let pair = Pair(source: ticket.scope.source)
        let old = entries[pair]
        guard old?.attempt == ticket.replaces else { return false }
        if ticket.replaces != nil, !allowsRecoveryCheck(ticket) { return false }
        entries[pair] = Pending(attempt: ticket.id, earlier: old?.earlier ?? old?.attempt)
        return true
    }

    public mutating func resolve(source: String, attempt: UUID) {
        let pair = Pair(source: source)
        if entries[pair]?.attempt == attempt { entries.removeValue(forKey: pair) }
    }

    /// Only for a positively confirmed no-start. A thrown error after handing off
    /// to Apple's preparation does not furnish that evidence.
    public mutating func abandonBeforeNativeStart(_ ticket: TranslationPackInstallState.Ticket) {
        let pair = Pair(source: ticket.scope.source)
        guard let entry = entries[pair], entry.attempt == ticket.id else { return }
        entries[pair] = entry.earlier.map { Pending(attempt: $0, earlier: nil) }
    }
}
