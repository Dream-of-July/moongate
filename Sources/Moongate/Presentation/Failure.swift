import MoongateCore

/// What went wrong with an item, as the interface needs it: one kind, one
/// sentence, one action that helps.
///
/// It is filled from the two classifications that exist today. They will be
/// replaced by a single one made where the tools run; the interface stays.
struct Failure: Equatable {
    enum Kind: Equatable {
        case signInRequired
        case componentMissing
        case componentOutdated
        case network
        case unsupportedLink
        case fileMissing
        case recognitionUnavailable
        case interrupted
        case subtitlesUnfinished
        case other
    }

    let kind: Kind
    let message: String
    let action: LibraryWorkspaceModel.ItemAction?

    /// nil for an item that is fine, still working, or was cancelled.
    ///
    /// `failure` is the classified cause, when the code that failed knew it; it is read
    /// before `linkFailure`, the kind the caller already derived (sign-in, or the add card's).
    static func kind(
        state: LibraryItemState?,
        attention: ProcessingAttentionKind?,
        linkFailure: LinkFailureKind?,
        failure: FailureKind? = nil
    ) -> Kind? {
        switch state {
        case .needsAttention, .failed, .partialSuccess, .interrupted: break
        default: return nil
        }
        switch failure?.linkFailureKind ?? linkFailure {
        case .loginRequired: return .signInRequired
        case .componentMissing: return .componentMissing
        case .componentOutdated: return .componentOutdated
        case .network: return .network
        case .unsupported: return .unsupportedLink
        case .other, .none: break
        }
        switch attention {
        case .loginRequired: return .signInRequired
        case .fileMissing: return .fileMissing
        case .capabilityUnavailable: return .recognitionUnavailable
        case .interrupted: return .interrupted
        case .processingFailed, .needsReview, .none: break
        }
        switch state {
        case .interrupted: return .interrupted
        case .partialSuccess: return .subtitlesUnfinished
        default: return .other
        }
    }
}
