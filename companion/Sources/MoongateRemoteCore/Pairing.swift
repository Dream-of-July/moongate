import Foundation
import Security

/// What the pairing QR code carries: how to reach the Mac and a one-time code.
/// After pairing the phone keeps `ticket` and `hostID`, never the code.
public struct PairingInvite: Codable, Equatable, Sendable {
    public static let scheme = "moongate"

    public var version: Int
    /// iroh endpoint ticket: the Mac's id, home relay and direct addresses.
    public var ticket: String
    public var code: String
    public var hostName: String
    public var expiresAt: Date

    public init(version: Int = RemoteProtocol.version, ticket: String, code: String, hostName: String, expiresAt: Date) {
        self.version = version
        self.ticket = ticket
        self.code = code
        self.hostName = hostName
        self.expiresAt = expiresAt
    }

    public var url: String {
        let data = (try? RemoteJSON.encoder.encode(self)) ?? Data()
        return "\(Self.scheme)://pair?d=" + Base64URL.encode(data)
    }

    /// Select a URL from values explicitly supplied by the system Paste button.
    /// This is parsing only; the app still checks expiry before opening a connection.
    public static func firstPastedURL(in values: [String]) -> String? {
        values.lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { PairingInvite(url: $0) != nil }
    }

    public init?(url text: String) {
        guard let comps = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              comps.scheme == Self.scheme, comps.host == "pair",
              let d = comps.queryItems?.first(where: { $0.name == "d" })?.value,
              let data = Base64URL.decode(d),
              let invite = try? RemoteJSON.decoder.decode(PairingInvite.self, from: data)
        else { return nil }
        self = invite
    }
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

public struct PairedDevice: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// The phone's iroh endpoint id. The QUIC handshake proves it, so it is
    /// the device's identity; there is no token to steal.
    public var id: String
    public var name: String
    public var model: String
    public var pairedAt: Date
    public var lastSeenAt: Date?

    public init(id: String, name: String, model: String, pairedAt: Date, lastSeenAt: Date? = nil) {
        self.id = id
        self.name = name
        self.model = model
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
    }
}

/// Where paired devices are kept. The development host uses a 0600 file; the
/// app will use the Keychain.
public protocol DeviceStore: Sendable {
    func load() -> [PairedDevice]
    func save(_ devices: [PairedDevice])
}

public final class MemoryDeviceStore: DeviceStore, @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [PairedDevice]
    public init(_ devices: [PairedDevice] = []) { self.devices = devices }
    public func load() -> [PairedDevice] { lock.lock(); defer { lock.unlock() }; return devices }
    public func save(_ devices: [PairedDevice]) { lock.lock(); self.devices = devices; lock.unlock() }
}

/// Decides who may talk to the host. A code works once, for a limited time,
/// and a few wrong guesses close the window.
public final class PairingGate: @unchecked Sendable {
    public static let codeLifetime: TimeInterval = 10 * 60
    public static let maxWrongAttempts = 5

    private struct Window {
        var code: String
        var expiresAt: Date
        var wrongAttempts = 0
    }

    /// Why an open window closed by itself, so the host can stop showing
    /// its code.
    public enum WindowClosed: Equatable, Sendable {
        /// A phone used the code; it may be one that was paired before.
        case paired(PairedDevice)
        /// Too many wrong codes.
        case tooManyWrongCodes
    }

    private let lock = NSLock()
    private let store: DeviceStore
    private let now: @Sendable () -> Date
    private var devices: [PairedDevice]
    private var window: Window?
    private var onWindowClosed: (@Sendable (WindowClosed) -> Void)?

    public init(store: DeviceStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
        self.devices = store.load()
    }

    /// Opens a pairing window and returns its code, replacing any open one.
    @discardableResult
    public func openWindow(lifetime: TimeInterval = PairingGate.codeLifetime) -> (code: String, expiresAt: Date) {
        let code = Self.randomCode()
        let expires = now().addingTimeInterval(lifetime)
        lock.lock(); window = Window(code: code, expiresAt: expires); lock.unlock()
        return (code, expires)
    }

    /// Called, off the gate's lock, when a phone used the code or wrong
    /// codes closed the window. Not called for `closeWindow()` or expiry.
    public func observeWindowClosed(_ handler: @escaping @Sendable (WindowClosed) -> Void) {
        lock.lock(); onWindowClosed = handler; lock.unlock()
    }

    public func closeWindow() {
        lock.lock(); window = nil; lock.unlock()
    }

    public var isWindowOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let w = window else { return false }
        return w.expiresAt > now()
    }

    public func pair(code: String, deviceID: String, name: String, model: String) -> Result<PairedDevice, RemoteFailure> {
        let (result, closed, handler) = lockedPair(code: code, deviceID: deviceID, name: name, model: model)
        if let closed { handler?(closed) }
        return result
    }

    private func lockedPair(code: String, deviceID: String, name: String, model: String)
        -> (Result<PairedDevice, RemoteFailure>, WindowClosed?, (@Sendable (WindowClosed) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        guard var w = window, w.expiresAt > now() else {
            window = nil
            return (.failure(RemoteFailure(.pairingClosed, "配对码已过期，请在 Mac 上重新显示二维码")), nil, nil)
        }
        guard Self.constantTimeEqual(code, w.code) else {
            w.wrongAttempts += 1
            let tooMany = w.wrongAttempts >= Self.maxWrongAttempts
            window = tooMany ? nil : w
            return (.failure(RemoteFailure(.pairingCodeWrong, "配对码不对，请重新扫描 Mac 上的二维码")),
                    tooMany ? .tooManyWrongCodes : nil, onWindowClosed)
        }
        window = nil
        let device = PairedDevice(
            id: deviceID,
            name: String(name.prefix(80)),
            model: String(model.prefix(40)),
            pairedAt: now(),
            lastSeenAt: now()
        )
        devices.removeAll { $0.id == deviceID }
        devices.append(device)
        store.save(devices)
        return (.success(device), .paired(device), onWindowClosed)
    }

    public func isPaired(_ deviceID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return devices.contains { $0.id == deviceID }
    }

    /// Records that a paired device connected; saved at most once a minute.
    public func noteSeen(_ deviceID: String) {
        lock.lock(); defer { lock.unlock() }
        guard let i = devices.firstIndex(where: { $0.id == deviceID }) else { return }
        let t = now()
        if let last = devices[i].lastSeenAt, t.timeIntervalSince(last) < 60 { return }
        devices[i].lastSeenAt = t
        store.save(devices)
    }

    /// Picks up changes another process made to the store.
    public func reload() {
        lock.lock(); devices = store.load(); lock.unlock()
    }

    public var pairedDevices: [PairedDevice] {
        lock.lock(); defer { lock.unlock() }
        return devices
    }

    public func forget(_ deviceID: String) {
        lock.lock(); defer { lock.unlock() }
        devices.removeAll { $0.id == deviceID }
        store.save(devices)
    }

    /// 12 characters from an alphabet without look-alikes: about 60 bits.
    static func randomCode() -> String {
        let alphabet = Array("23456789ABCDEFGHJKMNPQRSTUVWXYZ")
        var bytes = [UInt8](repeating: 0, count: 12)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in x.indices { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}
