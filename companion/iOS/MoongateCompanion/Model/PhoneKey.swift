import Foundation
import MoongateStream
import Security

enum PhoneKey {
    typealias Problem = SubtitleEndpoint.Problem

    /// One atomic Keychain record per format. A different server must never
    /// inherit an existing key. No credentials in defaults or library entries.
    private struct Record: Codable {
        let endpoint: SubtitleEndpoint
        let secret: String
        let revision: UUID?
    }

    struct Approval {
        let endpoint: SubtitleEndpoint
        fileprivate let revision: UUID?
    }

    // Resolve only the explicitly selected service. No search through other
    // saved providers if this one was removed or the Keychain is locked.
    static func configuredTranslationService(for entry: StreamTranslation? = nil) -> StreamTranslation? {
        let service = entry ?? UserDefaults.standard.string(forKey: "stream.lastService").flatMap(StreamTranslation.init(rawValue:))
        guard let service, let endpoint = saved(service), (try? endpoint.validated()) != nil else { return nil }
        return service
    }

    static func approval(_ service: StreamTranslation) -> Approval? {
        guard let record = record(service) else { return nil }
        return Approval(endpoint: record.endpoint, revision: record.revision)
    }

    private static func query(_ service: StreamTranslation) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Moongate") + ".stream",
         kSecAttrAccount as String: service.rawValue]
    }

    private static func record(_ service: StreamTranslation) -> Record? {
        guard service.isCloud else { return nil }
        var match = query(service)
        match[kSecReturnData as String] = true
        var raw: CFTypeRef?
        guard SecItemCopyMatching(match as CFDictionary, &raw) == errSecSuccess, let data = raw as? Data else { return nil }
        if let saved = try? JSONDecoder().decode(Record.self, from: data), saved.endpoint.service == service { return saved }
        // Builds through 9904 stored only a DeepSeek token.
        guard service == .deepSeek, let endpoint = service.preset, let secret = String(data: data, encoding: .utf8),
              secret.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return Record(endpoint: endpoint, secret: secret, revision: nil)
    }

    static func saved(_ service: StreamTranslation) -> SubtitleEndpoint? { record(service)?.endpoint }

    static func remove(_ service: StreamTranslation) throws {
        guard service.isCloud else { throw Problem.address }
        let result = SecItemDelete(query(service) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw Problem.secret }
    }

    private static func token(for endpoint: SubtitleEndpoint, input: String) throws -> String {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        guard let previous = record(endpoint.service), try previous.endpoint.url() == endpoint.url() else { throw Problem.secret }
        return previous.secret
    }

    static func save(_ draft: SubtitleEndpoint, key: String) throws {
        _ = try draft.validated()
        var endpoint = draft
        endpoint.address = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
        endpoint.model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = try token(for: endpoint, input: key)
        _ = try endpoint.request(text: nil, secret: secret)
        let data = try JSONEncoder().encode(Record(endpoint: endpoint, secret: secret, revision: UUID()))
        let values: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let match = query(endpoint.service)
        let result = SecItemUpdate(match as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            guard SecItemAdd(match.merging(values) { _, new in new } as CFDictionary, nil) == errSecSuccess else { throw Problem.secret }
        } else if result != errSecSuccess { throw Problem.secret }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private static func send(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        let (body, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return body
        case 401, 403: throw Problem.authorization
        case 429: throw Problem.limited
        case 400, 404, 422: throw Problem.format
        default: throw Problem.unavailable
        }
    }

    static func models(_ endpoint: SubtitleEndpoint, key: String) async throws -> [String] {
        let request = try endpoint.request(text: nil, secret: token(for: endpoint, input: key))
        return try SubtitleEndpoint.models(await send(request))
    }

    static func sample(_ endpoint: SubtitleEndpoint, key: String) async throws -> String {
        let request = try endpoint.request(text: "Hello, world!", secret: token(for: endpoint, input: key))
        return try endpoint.translation(await send(request))
    }

    static func translate(_ text: String, with approval: Approval, instructions: String? = nil) async throws -> String {
        let approved = approval.endpoint
        guard let current = record(approved.service), current.endpoint == approved, current.revision == approval.revision else { throw Problem.changed }
        let request = try approved.request(text: text, secret: current.secret, instructions: instructions)
        return try approved.translation(await send(request), structured: instructions != nil)
    }
}
