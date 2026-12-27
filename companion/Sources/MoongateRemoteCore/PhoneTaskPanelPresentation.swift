/// Presentation of the phone's task sheet, not the authority for any
/// command, pairing, transfer or task snapshot.
public struct PhoneTaskPanelPresentation: Equatable {
    public enum MacQueue: Equatable {
        case noPair, connecting, offline, unavailable, syncing, needsReconnect, current
        public var showsNotice: Bool { self != .noPair && self != .current }
    }

    public enum AfterLocalWork: Equatable {
        case waitForConfirmation, stayOpen, dismiss
    }

    public let mac: MacQueue
    public let hasLocalWork: Bool
    public let hasMacRows: Bool

    public init(mac: MacQueue, hasLocalWork: Bool, hasMacRows: Bool) {
        self.mac = mac
        self.hasLocalWork = hasLocalWork
        self.hasMacRows = hasMacRows
    }

    /// Missing or last-known rows don't settle a paired Mac queue. Only use
    /// this decision while waiting for the last local job's finish to settle.
    public var afterLocalWork: AfterLocalWork {
        guard !hasLocalWork else { return .stayOpen }
        guard !mac.showsNotice else { return .waitForConfirmation }
        return hasMacRows ? .stayOpen : .dismiss
    }
}
