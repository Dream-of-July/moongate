import Foundation

/// One exact revision of the form, on one actual Mac connection.
public struct PaidAddDraft: Equatable, Sendable {
    public let key: AddRequest
    public let revision: UUID
    public let connection: UUID

    public init(key: AddRequest, revision: UUID, connection: UUID) {
        self.key = key
        self.revision = revision
        self.connection = connection
    }
}

/// The request and paid steps shown to the person. The preview scope can
/// include rejected/queued links, or just the links of a video-only alternative.
public struct PaidAddQuote: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let request: AddRequest
    public var draft: PaidAddDraft
    public let steps: [AddPreview.PaidStep]
    public let service: String?
    public let previewRequest: AddRequest

    public init(request: AddRequest, draft: PaidAddDraft, steps: [AddPreview.PaidStep],
                service: String?, previewRequest: AddRequest) {
        self.request = request
        self.draft = draft
        self.steps = steps
        self.service = service
        self.previewRequest = previewRequest
    }
}

/// Lifecycle of an open paid page. A new connection can only earn a new
/// quote through a read-only check. Only a later explicit tap may submit it.
public struct PaidAddSession: Sendable {
    public struct Pairing: Equatable, Sendable {
        public let hostID: String
        public let pairedAt: Date

        public init(hostID: String, pairedAt: Date) {
            self.hostID = hostID
            self.pairedAt = pairedAt
        }
    }

    public struct Context: Equatable, Sendable {
        public let pairing: Pairing?
        public let connection: UUID?

        public init(pairing: Pairing?, connection: UUID?) {
            self.pairing = pairing
            self.connection = connection
        }
    }

    public struct Check: Equatable, Sendable {
        public let id: UUID
        public let connection: UUID
        public let request: AddRequest
    }

    public struct Submission: Equatable, Sendable {
        public let id: UUID
        public let request: AddRequest
    }

    public enum Phase: Equatable, Sendable {
        case ready, waiting, checking(Check), failed(String), submitting(Submission), invalid
    }

    public enum Review: Equatable, Sendable {
        case ignored, paid(changed: Bool), reviewed
    }

    /// Stable navigation identity, separate from the quote's action identity.
    public let id = UUID()
    public private(set) var quote: PaidAddQuote
    public private(set) var omitted: Set<AddPreview.PaidStep> = []
    public private(set) var phase: Phase = .ready
    public private(set) var interruptedSubmission = false
    private var context: Context

    public init(quote: PaidAddQuote, context: Context) {
        self.quote = quote
        self.context = context
    }

    public func belongs(to pairing: Pairing?) -> Bool {
        phase != .invalid && pairing != nil && context.pairing == pairing
    }

    public mutating func invalidate() {
        phase = .invalid
    }

    /// Returns false when the old quote must be discarded entirely.
    @discardableResult
    public mutating func synchronize(_ current: Context) -> Bool {
        guard belongs(to: current.pairing) else {
            invalidate()
            return false
        }
        if current != context {
            if case .submitting = phase { interruptedSubmission = true }
            context = current
            phase = .waiting
        }
        return true
    }

    public func canSubmit(in current: Context) -> Bool {
        phase == .ready && current == context && current.pairing != nil
            && current.connection == quote.draft.connection
    }

    public mutating func replaceQuote(_ quote: PaidAddQuote, keepingOmissions: Bool) {
        self.quote = quote
        if keepingOmissions { omitted.formIntersection(quote.steps) }
        else { omitted.removeAll() }
        phase = .ready
        interruptedSubmission = false
    }

    public mutating func toggle(_ step: AddPreview.PaidStep) {
        guard step.isOptionalForAdd, quote.steps.contains(step), phase != .invalid else { return }
        if case .submitting = phase { return }
        if !omitted.insert(step).inserted { omitted.remove(step) }
    }

    public mutating func beginCheck(in current: Context) -> Check? {
        guard current == context, belongs(to: current.pairing), let connection = current.connection else { return nil }
        switch phase {
        case .waiting, .failed: break
        default: return nil
        }
        var request = quote.previewRequest
        request.paidStepsConfirmed = false
        request.confirmedPaidSteps = []
        request.confirmedPaidService = nil
        let check = Check(id: UUID(), connection: connection, request: request)
        phase = .checking(check)
        return check
    }

    private func isChecking(_ check: Check, in current: Context) -> Bool {
        current == context && phase == .checking(check)
    }

    public mutating func complete(_ check: Check, in current: Context, preview: AddPreview) -> Review {
        guard isChecking(check, in: current) else { return .ignored }
        let links = preview.linksNeedingSubmission
        guard preview.rejected.isEmpty, !links.isEmpty, !preview.paidSteps.isEmpty else {
            invalidate()
            return .reviewed
        }

        let changed = Set(quote.steps) != Set(preview.paidSteps) || quote.service != preview.paidService
            || Set(quote.request.links) != Set(links)
        var accepted = check.request
        accepted.links = links
        let draft = PaidAddDraft(key: quote.draft.key, revision: quote.draft.revision, connection: check.connection)
        quote = PaidAddQuote(request: accepted, draft: draft, steps: preview.paidSteps,
                             service: preview.paidService, previewRequest: check.request)
        omitted.formIntersection(preview.paidSteps)
        phase = .ready
        return .paid(changed: changed)
    }

    @discardableResult
    public mutating func fail(_ check: Check, in current: Context, reason: String) -> Bool {
        guard isChecking(check, in: current) else { return false }
        phase = .failed(reason)
        return true
    }

    public mutating func beginSubmission(_ action: PaidAddAvailability.Action, in current: Context) -> Submission? {
        guard canSubmit(in: current) else { return nil }
        var request = quote.request
        switch action {
        case .confirm:
            request = request.confirming(quote.steps, service: quote.service, excluding: omitted)
        case .videoOnly:
            request.output = .videoOnly
            request.targetLanguage = nil
            request.screenText = false
            request.glosses = false
            request.paidStepsConfirmed = false
            request.confirmedPaidSteps = []
            request.confirmedPaidService = nil
        case .reconnect:
            return nil
        }
        let submission = Submission(id: UUID(), request: request)
        phase = .submitting(submission)
        return submission
    }

    public func accepts(_ submission: Submission, in current: Context) -> Bool {
        current == context && phase == .submitting(submission)
    }

    @discardableResult
    public mutating func finishSubmission(_ submission: Submission, in current: Context) -> Bool {
        guard accepts(submission, in: current) else { return false }
        phase = .ready
        return true
    }
}
