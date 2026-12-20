/// The native bottom bar has a separate five-second idle budget. This does
/// not change the SwiftUI title tools or AVKit’s built-in presentation.
enum NativeTransportIdleDelay {
    static let seconds: Double = 5
}

/// Unknown or departed windows must not certify a native transport mutation.
enum NativeWindowTransportOwnership {
    static func transition<Window: Equatable>(owner: Window?, requesting window: Window,
                                              visible: Bool, changingFullScreen: Bool?) -> Bool? {
        guard visible, owner == window else { return nil }
        return changingFullScreen
    }

    /// A Tab may wake after a resolved physical press even within the usual
    /// pointer double-click window. It may not touch a pressed or transitioning view.
    static func permitsStyleChange(pressedMouse: Bool, waitingForClick: Bool,
                                   keyboardWake: Bool, windowTransition: Bool?) -> Bool {
        !pressedMouse && (!waitingForClick || keyboardWake) && windowTransition == false
    }

    /// The key event itself still belongs to AppKit. This only permits a
    /// synchronous reveal in the currently owned player.
    static func permitsOwnerReveal(ownsVisibleWindow: Bool, ownsCurrentPlayer: Bool, menuOpen: Bool) -> Bool {
        ownsVisibleWindow && ownsCurrentPlayer && !menuOpen
    }
}

// Value-only idle ownership for the stable Mac AVKit coordinator.
// No Foundation, platform events, wall clock, Observation, or style writes.
struct IdleTransportPolicy<Pointer: Equatable> {
    enum Change: Equatable { case unchanged, hide, show }

    private var lastPicturePointer: Pointer?
    private var idleSince: Double = 0

    /// A pressed pointer, unsettled click/transition or manual hide owns the
    /// existing style. Discard idle age without issuing a conflicting write.
    mutating func suspend() {
        lastPicturePointer = nil
    }

    /// Pause, focus loss or mouse exit return ownership to stock AVKit only if
    /// the automatic policy took it. Normal visible state is an idempotent no-op.
    mutating func resumeStock(isHidden: Bool) -> Change {
        suspend()
        return isHidden ? .show : .unchanged
    }

    mutating func sample(at pointer: Pointer, now: Double, restSeconds: Double,
                         isHidden: Bool, protected: Bool, keyboardWake: Bool,
                         canCertifyPicture: @autoclosure () -> Bool,
                         chromeShown: @autoclosure () -> Bool) -> Change {
        if lastPicturePointer != pointer || keyboardWake {
            lastPicturePointer = pointer
            idleSince = now
        }
        if protected { idleSince = now }
        let safePicture = isHidden || canCertifyPicture()
        let idle = now - idleSince >= restSeconds
        let hide = idle && !protected && safePicture && !chromeShown()
        return hide == isHidden ? .unchanged : (hide ? .hide : .show)
    }
}
