import Security
import XCTest
@testable import Moongate
@testable import MoongateCore

/// Reading a saved key can make macOS ask for the login password, so it must
/// wait until a key is needed, and a refusal must not cost the user the key.
final class CredentialPromptTests: XCTestCase {
    private final class RecordingStore: CredentialStore, @unchecked Sendable {
        var reads: [String] = []
        func get(_ key: String) -> String? { reads.append(key); return nil }
        func set(_ key: String, _ value: String) throws {}
        func delete(_ key: String) {}
    }

    private final class Keychain: @unchecked Sendable {
        var status: OSStatus
        var deletions = 0
        init(status: OSStatus) { self.status = status }

        func store() -> KeychainCredentialStore {
            KeychainCredentialStore(
                service: "moongate.tests",
                copyMatching: { _, result in
                    if self.status == errSecSuccess { result?.pointee = Data("key".utf8) as CFData }
                    return self.status
                },
                deleteMatching: { _ in self.deletions += 1; return errSecSuccess }
            )
        }
    }

    @MainActor
    func testStartingTheAppReadsNoSavedKeys() {
        let store = RecordingStore()
        let previous = AppSettings.credentialStore
        AppSettings.credentialStore = store
        defer { AppSettings.credentialStore = previous }

        _ = QueueManager()
        _ = ViewModel(updater: UpdateService(startsUpdater: false))

        XCTAssertEqual(store.reads, [])
    }

    func testAKeyThatCouldNotBeReadIsNotDeleted() {
        for refusal in [errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed] {
            let keychain = Keychain(status: refusal)
            let store = keychain.store()
            XCTAssertNil(store.get("aiAuthToken"))
            store.delete("aiAuthToken")
            XCTAssertEqual(keychain.deletions, 0)
        }
    }

    func testClearingAReadableKeyStillDeletesIt() {
        let keychain = Keychain(status: errSecAuthFailed)
        let store = keychain.store()
        XCTAssertNil(store.get("aiAuthToken"))
        keychain.status = errSecSuccess
        XCTAssertEqual(store.get("aiAuthToken"), "key")
        store.delete("aiAuthToken")
        XCTAssertEqual(keychain.deletions, 1)
    }
}
