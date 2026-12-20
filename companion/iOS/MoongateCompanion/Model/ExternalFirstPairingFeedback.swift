/// Presentation state only. It receives the existing classified sentence,
/// never the incoming URL, invitation, host identity or underlying error.
struct ExternalFirstPairingFeedback: Equatable {
    struct Notice: Identifiable, Equatable {
        let id: UInt64
        let message: String
    }

    private enum Pending: Equatable { case outside(Notice), inline(String) }
    private enum OutsideSurface: Equatable { case waiting, home, welcome }

    private var serial: UInt64 = 0
    private var pending: Pending?
    private var requestedFocusFor: UInt64?
    private var inlineVisible = false
    private var outsideSurface = OutsideSurface.waiting

    private var outsideNotice: Notice? {
        guard !inlineVisible, case let .outside(notice)? = pending else { return nil }
        return notice
    }

    var homeNotice: Notice? { outsideSurface == .home ? outsideNotice : nil }
    var welcomeNotice: Notice? { outsideSurface == .welcome ? outsideNotice : nil }
    var inlineMessage: String? {
        guard inlineVisible, case let .inline(message)? = pending else { return nil }
        return message
    }

    mutating func setWelcomeVisible(_ visible: Bool) {
        outsideSurface = visible ? .welcome : .home
    }

    /// Request focus once from the current owner. Mounting, requesting focus
    /// and moving between surfaces are not acknowledgments of the notice.
    mutating func claimOutsideFocus(id: UInt64, onWelcome: Bool) -> Bool {
        let current = onWelcome ? welcomeNotice : homeNotice
        guard current?.id == id, requestedFocusFor != id else { return false }
        requestedFocusFor = id
        return true
    }

    mutating func show(classified message: String) {
        if inlineVisible {
            pending = .inline(message)
        } else {
            serial &+= 1
            pending = .outside(Notice(id: serial, message: message))
        }
    }

    mutating func setInlineVisible(_ visible: Bool) {
        guard inlineVisible != visible else { return }
        inlineVisible = visible
        // Navigation parks an unacknowledged outside notice. A failure
        // received on this page belongs only to this inline visit.
        if !visible, case .inline? = pending { pending = nil }
    }

    mutating func dismissOutside(id: UInt64) {
        guard outsideNotice?.id == id else { return }
        pending = nil
    }

    mutating func clear() { pending = nil }
}
