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

extension Error {
    /// The typed failure, when the code that threw this error classified it.
    public var moongateFailure: Failure? {
        (self as? ClassifiedError)?.failure
    }

    /// The `MoongateError` behind this error: the error itself, or the one a
    /// `ClassifiedError` carries. nil for any other error.
    public var legacyMoongateError: MoongateError? {
        if let classified = self as? ClassifiedError { return classified.legacy }
        return self as? MoongateError
    }
}
