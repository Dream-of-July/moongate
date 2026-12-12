import Foundation

/// An error whose cause was classified where it happened, next to the error
/// the app has always thrown there.
///
/// `legacy` keeps today's sentence and today's case, so nothing a person sees
/// changes: `errorDescription` forwards to it. `failure` is the typed
/// classification that screens read first. Code that matches on
/// `MoongateError` must look through this wrapper with `legacyMoongateError`.
public struct ClassifiedError: LocalizedError, Sendable {
    public let failure: Failure
    public let legacy: MoongateError

    public init(failure: Failure, legacy: MoongateError) {
        self.failure = failure
        self.legacy = legacy
    }

    public var errorDescription: String? { legacy.errorDescription }
    public var failureReason: String? { legacy.failureReason }
    public var recoverySuggestion: String? { legacy.recoverySuggestion }
}

/// An error that knows its own classification without a `MoongateError` behind it:
/// its own `errorDescription` is the sentence a person reads.
public protocol FailureCarrying: Error {
    var failure: Failure { get }
}

extension ClassifiedError: FailureCarrying {}

extension Error {
    /// The typed failure, when the code that threw this error classified it.
    public var moongateFailure: Failure? {
        (self as? any FailureCarrying)?.failure
    }

    /// The `MoongateError` behind this error: the error itself, or the one a
    /// `ClassifiedError` carries. nil for any other error.
    public var legacyMoongateError: MoongateError? {
        if let classified = self as? ClassifiedError { return classified.legacy }
        return self as? MoongateError
    }
}
