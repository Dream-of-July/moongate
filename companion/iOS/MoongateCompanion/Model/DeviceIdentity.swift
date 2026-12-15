import Foundation
import Security
import UIKit
import VideoToolbox
import MoongateRemoteCore

/// This phone's iroh key, kept in the Keychain on this device only. The Mac
/// knows the phone by the id derived from it.
enum DeviceKey {
    private static let service = "com.moongate.companion"
    private static let account = "device-key"

    static func load() throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        let found = SecItemCopyMatching(query as CFDictionary, &item)
        if found == errSecSuccess, let data = item as? Data, data.count == 32 {
            return data
        }
        // Only a key that is missing or unusable is replaced. Any other
        // answer (locked before the first unlock, a passing Keychain error)
        // keeps the one the Mac knows: replacing it would unpair the phone.
        guard found == errSecSuccess || found == errSecItemNotFound else { throw DeviceKeyError() }
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw DeviceKeyError() }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: key,
        ]
        SecItemDelete(add as CFDictionary)
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw DeviceKeyError() }
        return key
    }
}

/// The Keychain would not make or keep the key. The screens say it in
/// plain words (`AppModel.describe`).
struct DeviceKeyError: Error {}

enum DeviceInfo {
    static var name: String { UIDevice.current.name }

    /// "iPhone18,4".
    static var model: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// What this phone decodes in hardware, plus H.264 and H.265, which
    /// every supported iPhone plays.
    static let decoders: Set<VideoCodec> = {
        var set: Set<VideoCodec> = [.h264, .hevc]
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) { set.insert(.av1) }
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9) { set.insert(.vp9) }
        return set
    }()

    static var hello: Hello {
        Hello(appVersion: appVersion, deviceName: name, deviceModel: model, decoders: decoders)
    }
}

/// The Mac this phone is paired with. Holds no secret: the Mac checks the
/// phone's key, and the phone checks the Mac's id.
struct StoredPairing: Codable, Equatable {
    var hostID: String
    var hostName: String
    var ticket: String
    var pairedAt: Date

    private static let key = "pairing.v1"

    static func load() -> StoredPairing? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(StoredPairing.self, from: data)
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// The Mac whose library, covers and watch history are still kept after
    /// it dropped this phone, so pairing it again keeps them.
    static var previousHostID: String? {
        get { UserDefaults.standard.string(forKey: "pairing.previousHost.v1") }
        set { UserDefaults.standard.set(newValue, forKey: "pairing.previousHost.v1") }
    }
}
