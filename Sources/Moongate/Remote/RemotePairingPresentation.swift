import Foundation
import MoongateCore
import MoongateRemoteHost

/// What the pairing view shows, read from `RemoteHostController`'s state.
/// The Settings sheet and the home page's iPhone popover show the same one.
enum RemotePairingPhase: Equatable {
    case problem(RemoteHostController.Problem)
    case paired(String)
    case invite(RemoteHostController.Invite)
    case expired
    case preparing

    init(
        problem: RemoteHostController.Problem?,
        justPaired: String?,
        invite: RemoteHostController.Invite?,
        isPreparing: Bool
    ) {
        if let problem {
            self = .problem(problem)
        } else if let justPaired {
            self = .paired(justPaired)
        } else if let invite {
            self = .invite(invite)
        } else if isPreparing {
            self = .preparing
        } else {
            // Expired, or closed some other way (wrong codes, the other
            // pairing view): a spinner would wait forever, so offer a new code.
            self = .expired
        }
    }

    @MainActor
    init(_ remote: RemoteHostController) {
        self.init(
            problem: remote.problem, justPaired: remote.justPaired,
            invite: remote.invite, isPreparing: remote.isPreparingInvite
        )
    }

    /// The steps to install and scan help only until a phone has paired or
    /// something went wrong.
    var showsSteps: Bool {
        switch self {
        case .invite, .expired, .preparing: true
        case .problem, .paired: false
        }
    }

    /// Asking again can help only when the library was still opening or the
    /// connection could not start. Another copy of the app or the keychain
    /// will say the same thing again.
    var canRetry: Bool {
        switch self {
        case .expired, .problem(.notReady), .problem(.network): true
        default: false
        }
    }

    /// "9:41": minutes and seconds left.
    static func remaining(until date: Date, now: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// The home page's iPhone popover: the paired phones, or pairing one.
enum RemotePhonePanelMode: Equatable {
    case devices
    case pairing

    /// With no phone paired there is nothing to list, so it pairs straight
    /// away; otherwise it lists them until "Pair Another" is chosen.
    init(hasDevices: Bool, pairingChosen: Bool) {
        self = hasDevices && !pairingChosen ? .devices : .pairing
    }
}

/// Where to read how to install the iPhone app: the README's "iPhone"
/// section, in the interface's language.
enum RemoteInstallGuide {
    static func url(for language: ResolvedLanguage) -> URL {
        let file = switch language {
        case .en: ""
        case .zhHans: "/blob/master/README.zh-Hans.md"
        case .zhHant: "/blob/master/README.zh-Hant.md"
        }
        return URL(string: "https://github.com/Dream-of-July/moongate\(file)#iphone")!
    }
}
