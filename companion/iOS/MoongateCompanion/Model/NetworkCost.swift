import Foundation
import Network
import Observation

/// Whether more traffic on the phone's connection costs nothing: Wi-Fi or
/// wired, not cellular, a personal hotspot or Low Data Mode. A home network
/// often reaches the Mac by an IPv6 address that does not look local, so the
/// address alone cannot tell.
@MainActor
@Observable
final class NetworkCost {
    static let shared = NetworkCost()

    private(set) var isUnmetered = false
    @ObservationIgnored private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let unmetered = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            Task { @MainActor in
                if self?.isUnmetered != unmetered { self?.isUnmetered = unmetered }
            }
        }
        monitor.start(queue: DispatchQueue(label: "moongate.network-cost"))
    }
}
