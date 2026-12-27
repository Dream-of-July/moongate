import CoreImage
import Foundation
import MoongateCore
import MoongateRemoteCore
import MoongateRemoteKit
import SystemConfiguration

/// The network side the controller drives; `RemoteServer` in the app, a fake
/// in tests (no test opens a network endpoint).
public protocol RemoteServing: AnyObject, Sendable {
    @discardableResult
    func start(onlineTimeout: Double) async throws -> String
    func stop() async
    func invite(hostName: String) throws -> PairingInvite
}

extension RemoteServer: RemoteServing {}

/// Owns the phone service for the app's lifetime: when it runs, pairing, and
/// the paired phones.
///
/// Phone access stays off until a phone has been paired. The service runs only
/// when the app's library is ready, this copy of the app owns the job file,
/// and a phone is paired or a pairing window is open. The Keychain is not read
/// at launch unless a phone was paired before (a plain flag in the defaults,
/// with no secret in it, says so), or the person starts pairing.
@MainActor
public final class RemoteHostController: ObservableObject {
    public struct Device: Identifiable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var model: String
        public var pairedAt: Date
        public var lastSeenAt: Date?
    }

    public struct Invite: Equatable, Sendable {
        /// What the QR code carries.
        public var url: String
        public var expiresAt: Date
    }

    public enum Problem: Equatable, Sendable {
        /// The library is still opening.
        case notReady
        /// Another copy of Moongate owns the library on this Mac.
        case anotherCopy
        /// The Keychain did not give or keep the phone keys.
        case keychain
        /// A removed phone could not be taken out of the Keychain; it may be
        /// back after the app opens again.
        case removalNotSaved
        /// The network endpoint could not start.
        case network
    }

    /// Paired phones, earliest first.
    @Published public private(set) var devices: [Device] = []
    /// The open pairing invite.
    @Published public private(set) var invite: Invite?
    /// Getting the service up for a pairing invite.
    @Published public private(set) var isPreparingInvite = false
    /// The last invite ran out before a phone used it.
    /// Read by tests; no view shows it since the pairing views follow `invite`.
    public private(set) var inviteExpired = false
    /// The phone that paired while the invite was open.
    @Published public private(set) var justPaired: String?
    @Published public private(set) var problem: Problem?
    /// Whether the service is up. No view shows it, so it is not published.
    public private(set) var isServing = false

    public static let pairedFlagKey = "remote.hasPairedDevices"

    private let defaults: UserDefaults
    private let makeCredentials: () -> CredentialStore
    private let makeServer: (Data, RemoteRequestHandler) -> RemoteServing
    private let probeDirectory: URL?
    private let hostName: () -> String

    private var bridge: RemoteAppBridge?
    private var attachmentID: ObjectIdentifier?
    private var ready = false
    private var ownsJobFile = false
    private var store: KeychainHostStore?
    private var gate: PairingGate?
    private var server: RemoteServing?
    private var source: AppLibrarySource?
    private var pairingRequested = false
    /// Who opened the pairing window: only that view closes it.
    private var pairingOwner: UUID?
    /// Phones removed whose removal is not in the Keychain yet.
    private var unsavedRemovals: Set<String> = []
    private var transition: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var generation = 0

    /// How long to wait before trying again after the service could not start
    /// for the phones already paired.
    static let retryDelay: Duration = .seconds(30)

    public init(
        defaults: UserDefaults = .standard,
        credentials: @escaping () -> CredentialStore = { KeychainCredentialStore(service: KeychainHostStore.keychainService) },
        makeServer: @escaping (Data, RemoteRequestHandler) -> RemoteServing = {
            RemoteServer(secretKey: $0, handler: $1, log: { DiagnosticLog.shared.info($0, category: "remote") })
        },
        probeDirectory: URL? = MediaProbe.defaultDirectory(),
        hostName: @escaping () -> String = RemoteHostController.computerName
    ) {
        self.defaults = defaults
        self.makeCredentials = credentials
        self.makeServer = makeServer
        self.probeDirectory = probeDirectory
        self.hostName = hostName
    }

    /// The name people gave this Mac, e.g. "七月的 MacBook Pro".
    public nonisolated static func computerName() -> String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    }

    // MARK: Lifetime

    /// Connects the app. Attaching again over the same app models changes
    /// nothing; a new main window replaces the old one's bridge.
    public func attach(_ bridge: RemoteAppBridge) {
        guard bridge.attachmentID != attachmentID else { return }
        if self.bridge != nil { stopServer(reason: Self.closingReason) }
        self.bridge = bridge
        attachmentID = bridge.attachmentID
        ready = false
        ownsJobFile = false
        generation += 1
        let generation = generation
        Task { [weak self] in
            let owns = await bridge.waitUntilReady()
            guard let self, self.generation == generation else { return }
            self.ready = true
            self.ownsJobFile = owns
            if owns, self.defaults.bool(forKey: Self.pairedFlagKey) {
                self.openStore()
            }
            if self.problem == .notReady || self.problem == .anotherCopy { self.problem = nil }
            self.evaluate()
        }
    }

    /// The app is quitting: tell the phones, then let go of the network.
    public func stop() {
        retry?.cancel()
        expiry?.cancel()
        stopServer(reason: Self.closingReason)
        bridge = nil
        attachmentID = nil
        ready = false
    }

    static let closingReason = "Mac 上的月之门已关闭"

    // MARK: Pairing

    /// Opens a pairing window for the view `owner`, replacing any other's.
    public func startPairing(owner: UUID? = nil) {
        pairingOwner = owner
        problem = nil
        justPaired = nil
        inviteExpired = false
        guard ready else {
            problem = .notReady
            return
        }
        guard ownsJobFile else {
            problem = .anotherCopy
            return
        }
        pairingRequested = true
        openStore()
        if server != nil {
            openInvite()
        } else {
            isPreparingInvite = true
            evaluate()
        }
    }

    /// Closes the pairing window. A view passes the `owner` it opened it
    /// with, so closing one view leaves a window another view opened alone.
    public func cancelPairing(owner: UUID? = nil) {
        if let owner, owner != pairingOwner { return }
        pairingOwner = nil
        gate?.closeWindow()
        expiry?.cancel()
        invite = nil
        isPreparingInvite = false
        pairingRequested = false
        evaluate()
    }

    /// Forgets a phone. It can no longer connect; its open streams end now.
    public func forget(_ deviceID: String) {
        guard let gate else { return }
        unsavedRemovals.insert(deviceID)
        gate.forget(deviceID)
        source?.dropSubscribers()
    }

    // MARK: Service

    private func evaluate() {
        let wanted = ready && ownsJobFile && bridge != nil && (!devices.isEmpty || pairingRequested)
        if wanted, server == nil, transition == nil {
            startServer()
        } else if !wanted, server != nil {
            stopServer(reason: "Mac 上的月之门已停止连接手机")
        }
    }

    private func openStore() {
        guard store == nil else { return }
        let store = KeychainHostStore(credentials: makeCredentials())
        store.observeSaves { [weak self] devices, saved in
            Task { @MainActor in self?.devicesSaved(devices, saved: saved) }
        }
        self.store = store
        let gate = PairingGate(store: store)
        gate.observeWindowClosed { [weak self] closed in
            Task { @MainActor in self?.windowClosed(closed) }
        }
        self.gate = gate
        publish(gate.pairedDevices)
    }

    private func startServer() {
        guard let bridge, let store, let gate else {
            isPreparingInvite = false
            return
        }
        let key: Data
        do {
            key = try store.hostKey()
        } catch {
            problem = .keychain
            pairingRequested = false
            isPreparingInvite = false
            return
        }
        let source = AppLibrarySource(
            bridge: bridge,
            hostName: hostName(),
            fileIDSalt: KeychainHostStore.fileIDSalt(hostKey: key),
            probe: MediaProbe(directory: probeDirectory),
            acceptsSummaryRequests: true
        )
        let receipts = LibraryStore.defaultDirectory.appendingPathComponent("RemoteReceipts", isDirectory: true)
        let server = makeServer(key, RemoteRequestHandler(source: source, gate: gate, receiptDirectory: receipts))
        retry?.cancel()
        transition = Task { [weak self] in
            do {
                try await server.start(onlineTimeout: 15)
            } catch {
                guard let self else { return }
                DiagnosticLog.shared.error("phone service did not start: \(error.localizedDescription)", category: "remote")
                self.transition = nil
                self.problem = .network
                self.pairingRequested = false
                self.isPreparingInvite = false
                self.scheduleRetry()
                return
            }
            guard let self else { return }
            self.transition = nil
            self.server = server
            self.source = source
            self.isServing = true
            if self.problem == .network { self.problem = nil }
            if self.pairingRequested, self.invite == nil { self.openInvite() }
            self.evaluate()
        }
    }

    private func stopServer(reason: String) {
        guard let server else { return }
        source?.close(reason: reason)
        self.server = nil
        source = nil
        isServing = false
        let pending = transition
        transition = Task { [weak self] in
            await pending?.value
            await server.stop()
            guard let self else { return }
            self.transition = nil
            self.evaluate()
        }
    }

    /// Phones already paired expect the Mac to come back by itself.
    private func scheduleRetry() {
        guard !devices.isEmpty else { return }
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: Self.retryDelay)
            guard !Task.isCancelled, let self else { return }
            self.evaluate()
        }
    }

    private func openInvite() {
        isPreparingInvite = false
        guard let server else { return }
        do {
            let made = try server.invite(hostName: hostName())
            invite = Invite(url: made.url, expiresAt: made.expiresAt)
            scheduleExpiry(made.expiresAt)
        } catch {
            problem = .network
            pairingRequested = false
        }
    }

    private func scheduleExpiry(_ date: Date) {
        expiry?.cancel()
        expiry = Task { [weak self] in
            let wait = max(date.timeIntervalSinceNow, 0)
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self, self.invite?.expiresAt == date else { return }
            self.cancelPairing()
            self.inviteExpired = true
        }
    }

    private func devicesSaved(_ paired: [PairedDevice], saved: Bool) {
        let before = devices
        publish(paired)
        // Removed here or from the phone itself.
        for gone in Set(before.map(\.id)).subtracting(paired.map(\.id)).sorted() {
            DiagnosticLog.shared.info("phone removed: \(RemoteAudit.shortID(gone))\(saved ? "" : " (not saved)")", category: "remote")
        }
        defaults.set(!paired.isEmpty, forKey: Self.pairedFlagKey)
        // A removed phone that paired again is no longer a removal.
        unsavedRemovals.subtract(paired.map(\.id))
        if saved {
            unsavedRemovals.removeAll()
            if problem == .keychain || problem == .removalNotSaved { problem = nil }
        } else if !unsavedRemovals.isEmpty {
            problem = .removalNotSaved
        } else if !Self.onlyLastSeenChanged(from: before, to: paired) {
            // A missed "last connected" time is not worth an error that
            // hides an open code; the next save writes it.
            problem = .keychain
        }
        evaluate()
    }

    /// The open window closed by itself: a phone used the code (also one
    /// that was paired before), or wrong codes closed it.
    private func windowClosed(_ closed: PairingGate.WindowClosed) {
        switch closed {
        case .paired(let device):
            DiagnosticLog.shared.info("phone paired: \(RemoteAudit.shortID(device.id))", category: "remote")
            guard invite != nil else { return }
            justPaired = device.name
            expiry?.cancel()
            invite = nil
            pairingRequested = false
            pairingOwner = nil
            evaluate()
        case .tooManyWrongCodes:
            guard invite != nil else { return }
            cancelPairing()
            inviteExpired = true
        }
    }

    static func onlyLastSeenChanged(from before: [Device], to after: [PairedDevice]) -> Bool {
        let old = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard old.count == after.count else { return false }
        return after.allSatisfy { device in
            guard let known = old[device.id] else { return false }
            return known.name == device.name && known.model == device.model && known.pairedAt == device.pairedAt
        }
    }

    private func publish(_ paired: [PairedDevice]) {
        let list = paired
            .sorted { $0.pairedAt < $1.pairedAt }
            .map { Device(id: $0.id, name: $0.name, model: $0.model, pairedAt: $0.pairedAt, lastSeenAt: $0.lastSeenAt) }
        // The main window observes this controller; leave it alone when
        // nothing it shows changed.
        if list != devices { devices = list }
    }
}

/// The pairing QR code.
public enum RemoteQRCode {
    /// The code for `text`, `scale` pixels per module.
    public static func image(for text: String, scale: CGFloat = 8) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
