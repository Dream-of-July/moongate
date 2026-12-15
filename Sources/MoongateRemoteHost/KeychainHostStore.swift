import CryptoKit
import Foundation
import MoongateCore
import MoongateRemoteCore
import Security

/// The phone host's secrets: its network key and the paired phones. Kept in
/// the Keychain under its own service, beside (never inside) the app's
/// service credentials, through the same `CredentialStore` the app uses, so
/// tests run on an in-memory store.
public final class KeychainHostStore: DeviceStore, @unchecked Sendable {
    /// The Keychain service the app opens for this store.
    public static let keychainService = "moongate.remote"
    static let hostKeyName = "host-key"
    static let devicesName = "paired-devices"

    private let credentials: CredentialStore
    private let lock = NSLock()
    private var onSave: (@Sendable ([PairedDevice], Bool) -> Void)?

    public init(credentials: CredentialStore) {
        self.credentials = credentials
    }

    /// Called after every save with the devices and whether they were written.
    public func observeSaves(_ handler: @escaping @Sendable ([PairedDevice], Bool) -> Void) {
        lock.withLock { onSave = handler }
    }

    /// The host's network key, made on first use. The phone pins the host by
    /// it, so it must stay the same across launches.
    public func hostKey() throws -> Data {
        if let stored = credentials.get(Self.hostKeyName), let data = Data(base64Encoded: stored), data.count == 32 {
            return data
        }
        var data = Data(count: 32)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw RemoteHostError.keyUnavailable }
        do {
            try credentials.set(Self.hostKeyName, data.base64EncodedString())
        } catch {
            throw RemoteHostError.keyUnavailable
        }
        return data
    }

    /// The salt for file ids: secret, and the same across launches so a
    /// phone's cached ids keep working until the file changes.
    public static func fileIDSalt(hostKey: Data) -> Data {
        let key = SymmetricKey(data: hostKey)
        return Data(HMAC<SHA256>.authenticationCode(for: Data("moongate.remote.file-ids".utf8), using: key))
    }

    public func load() -> [PairedDevice] {
        guard let text = credentials.get(Self.devicesName),
              let devices = try? RemoteJSON.decoder.decode([PairedDevice].self, from: Data(text.utf8)) else { return [] }
        return devices
    }

    /// An empty list is written as one too, not deleted: a delete says
    /// nothing when it fails, and the last removed phone would then be paired
    /// again at the next launch without a word.
    public func save(_ devices: [PairedDevice]) {
        var saved = false
        if let data = try? RemoteJSON.encoder.encode(devices), let text = String(data: data, encoding: .utf8) {
            saved = (try? credentials.set(Self.devicesName, text)) != nil
        }
        let handler = lock.withLock { onSave }
        handler?(devices, saved)
    }
}

public enum RemoteHostError: Error, Equatable {
    /// The Keychain did not give or take the host key.
    case keyUnavailable
}
