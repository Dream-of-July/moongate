/// Connection availability for the phone's existing paid confirmation.
/// A recovered connection enables a later tap; it grants no fee consent.
public enum PaidAddAvailability: Equatable, Sendable {
    public enum Link: Sendable {
        case unpaired, connecting
        case offline(paired: Bool, retrying: Bool, needsPhoneUpdate: Bool)
        case online(supportsAdd: Bool)
    }

    public enum Action: Sendable { case confirm, videoOnly, reconnect }

    case ready, connecting, retrying, offline, unpaired, updateMac, updatePhone

    public init(link: Link) {
        switch link {
        case .unpaired: self = .unpaired
        case .connecting: self = .connecting
        case let .offline(paired, retrying, needsPhoneUpdate):
            if needsPhoneUpdate { self = .updatePhone }
            else if !paired { self = .unpaired }
            else { self = retrying ? .retrying : .offline }
        case let .online(supportsAdd): self = supportsAdd ? .ready : .updateMac
        }
    }

    public func allows(_ action: Action, sending: Bool, currentDraft: Bool) -> Bool {
        guard !sending, currentDraft else { return false }
        switch action {
        case .confirm, .videoOnly: return self == .ready
        case .reconnect: return self == .offline
        }
    }

    public var message: String? {
        switch self {
        case .ready: return nil
        case .connecting: return "正在连接 Mac"
        case .retrying: return "正在重新连接 Mac"
        case .offline: return "Mac 未连接"
        case .unpaired: return "请先配对 Mac"
        case .updateMac: return "请更新 Mac 上的月之门，再添加视频"
        case .updatePhone: return "请更新手机上的月之门"
        }
    }

    /// Quiet background retries should not repeatedly interrupt VoiceOver.
    /// Both states still have their own readable text on the page.
    public func announcement(after previous: Self) -> String? {
        guard self != previous else { return nil }
        switch (previous, self) {
        case (.retrying, .offline), (.offline, .retrying): return nil
        default: return message
        }
    }
}
