import Foundation

// MARK: - 凭证安全存储（SEC-CRED-001）

/// API Token 不再明文落进 settings.json，改存平台安全存储。
/// 实现由 App 注入（macOS = Keychain）；默认内存实现供 CLI/测试。与 Windows ICredentialStore 同构。
public protocol CredentialStore: Sendable {
    /// 取凭证；不存在返回 nil。
    func get(_ key: String) -> String?
    /// 写入/覆盖凭证；失败抛错（调用方据此保证「迁移失败不丢旧值」）。
    func set(_ key: String, _ value: String) throws
    /// 删除凭证（不存在时静默）。
    func delete(_ key: String)
}

/// 进程内内存实现：默认值 + 单测注入用，不持久化。
public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private var items: [String: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func get(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return items[key] }
    public func set(_ key: String, _ value: String) throws { lock.lock(); defer { lock.unlock() }; items[key] = value }
    public func delete(_ key: String) { lock.lock(); defer { lock.unlock() }; items[key] = nil }
}

#if canImport(Security)
import Security

/// macOS Keychain 凭证存储：每个 Token 作为通用密码项（kSecClassGenericPassword）存入登录钥匙串。
/// 仅本用户可读；settings.json 不再含明文。
public final class KeychainCredentialStore: CredentialStore, @unchecked Sendable {
    private let service: String
    private let copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    private let deleteMatching: @Sendable (CFDictionary) -> OSStatus
    private let lock = NSLock()
    /// Keys that exist but could not be read, e.g. because access was denied.
    private var unreadableKeys = Set<String>()

    public convenience init(service: String = "moongate.credentials") {
        self.init(service: service, copyMatching: SecItemCopyMatching, deleteMatching: SecItemDelete)
    }

    init(
        service: String,
        copyMatching: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
        deleteMatching: @escaping @Sendable (CFDictionary) -> OSStatus
    ) {
        self.service = service
        self.copyMatching = copyMatching
        self.deleteMatching = deleteMatching
    }

    private func markUnreadable(_ key: String, _ unreadable: Bool) {
        lock.lock(); defer { lock.unlock() }
        if unreadable { unreadableKeys.insert(key) } else { unreadableKeys.remove(key) }
    }

    private func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    public func get(_ key: String) -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &item)
        markUnreadable(key, status != errSecSuccess && status != errSecItemNotFound)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func set(_ key: String, _ value: String) throws {
        let data = Data(value.utf8)
        // 先尝试更新已存在项，不存在再新增。
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(baseQuery(key) as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess {
            markUnreadable(key, false)
            return
        }
        if updateStatus == errSecItemNotFound {
            var add = baseQuery(key)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus))
            }
            return
        }
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(updateStatus))
    }

    /// An unreadable item reaches the settings as an empty token, and saving
    /// an empty token deletes. Keep the item: the user never cleared it.
    public func delete(_ key: String) {
        lock.lock()
        let unreadable = unreadableKeys.contains(key)
        lock.unlock()
        guard !unreadable else { return }
        _ = deleteMatching(baseQuery(key) as CFDictionary)
    }
}
#endif

// MARK: - 凭证脱敏（日志/诊断输出）

/// 把 API Token 等敏感凭证脱敏后再打印到日志/CLI 输出，避免变相回显。
/// 规则：<=8 字符全打码（短 token 露任何前缀都可能泄露）；较长的只留前 6 字符 + 省略号。
/// 从 moongate-cli 的 maskToken 下沉到 Core，使其可被测试并供其它需要脱敏的表面复用。
public enum CredentialMasking {
    public static func masked(_ token: String) -> String {
        guard token.count > 8 else { return "…" }
        return String(token.prefix(6)) + "…"
    }
}
