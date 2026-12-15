import Foundation
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

/// When the phone service runs, and that the Keychain is left alone until a
/// phone is paired. In-memory defaults, credentials and server only.
@MainActor
final class RemoteHostControllerTests: XCTestCase {
    private final class Servers {
        var made: [FakeServer] = []
        var failsToStart = false
    }

    private final class Credentials {
        let store = FlakyCredentialStore()
        var opened = 0
    }

    /// The Keychain, with writes that can be made to fail.
    final class FlakyCredentialStore: CredentialStore, @unchecked Sendable {
        private let inner = InMemoryCredentialStore()
        private let lock = NSLock()
        private var failing = false
        var failsWrites: Bool {
            get { lock.withLock { failing } }
            set { lock.withLock { failing = newValue } }
        }
        func get(_ key: String) -> String? { inner.get(key) }
        func set(_ key: String, _ value: String) throws {
            if failsWrites { throw URLError(.cannotWriteToFile) }
            try inner.set(key, value)
        }
        func delete(_ key: String) { if !failsWrites { inner.delete(key) } }
    }

    private var defaults: UserDefaults!
    private var suiteName: String!
    private var servers: Servers!
    private var credentials: Credentials!

    override func setUp() async throws {
        suiteName = "mg-remote-host-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        servers = Servers()
        credentials = Credentials()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeController() -> RemoteHostController {
        let servers = servers!
        let credentials = credentials!
        return RemoteHostController(
            defaults: defaults,
            credentials: {
                credentials.opened += 1
                return credentials.store
            },
            makeServer: { _, handler in
                let server = FakeServer()
                server.handler = handler
                server.failsToStart = servers.failsToStart
                servers.made.append(server)
                return server
            },
            probeDirectory: nil,
            hostName: { "Test Mac" }
        )
    }

    private func pairOnePhoneBefore() {
        KeychainHostStore(credentials: credentials.store).save([Fixture.device])
        defaults.set(true, forKey: RemoteHostController.pairedFlagKey)
    }

    func testPhoneAccessStaysOffAndTheKeychainUnreadUntilAPhoneIsPaired() async {
        let controller = makeController()
        controller.attach(FakeBridge())
        await settle()
        XCTAssertFalse(controller.isServing)
        XCTAssertTrue(servers.made.isEmpty)
        XCTAssertEqual(credentials.opened, 0, "Nothing was paired, so the Keychain is not opened at launch")
        XCTAssertNil(controller.problem)
    }

    func testPairingStartsTheServiceAndCancellingStopsIt() async {
        let controller = makeController()
        controller.attach(FakeBridge())
        await settle()

        controller.startPairing()
        await waitUntil { controller.invite != nil }
        XCTAssertTrue(controller.isServing)
        XCTAssertEqual(servers.made.count, 1)
        XCTAssertEqual(servers.made.first?.invites, 1)
        XCTAssertEqual(credentials.opened, 1)
        XCTAssertTrue(controller.invite?.url.hasPrefix("moongate://pair") == true)
        XCTAssertFalse(controller.isPreparingInvite)

        controller.cancelPairing()
        await waitUntil { !controller.isServing }
        XCTAssertNil(controller.invite)
        await waitUntil { self.servers.made.first?.stopped == 1 }
    }

    func testAPhonePairedBeforeBringsTheServiceUpAtLaunch() async {
        pairOnePhoneBefore()
        let controller = makeController()
        controller.attach(FakeBridge())
        await waitUntil { controller.isServing }
        XCTAssertEqual(controller.devices.map(\.id), [Fixture.device.id])
        XCTAssertEqual(controller.devices.first?.name, Fixture.device.name)
    }

    func testRemovingTheLastPhoneTurnsTheServiceOffAndClearsTheFlag() async {
        pairOnePhoneBefore()
        let controller = makeController()
        controller.attach(FakeBridge())
        await waitUntil { controller.isServing }

        controller.forget(Fixture.device.id)
        await waitUntil { controller.devices.isEmpty }
        await waitUntil { !controller.isServing }
        XCTAssertFalse(defaults.bool(forKey: RemoteHostController.pairedFlagKey))
        XCTAssertEqual(KeychainHostStore(credentials: credentials.store).load(), [])
    }

    func testAnotherCopyOfTheAppNeverServes() async {
        pairOnePhoneBefore()
        let bridge = FakeBridge()
        bridge.ownsJobFile = false
        let controller = makeController()
        controller.attach(bridge)
        await settle()
        XCTAssertFalse(controller.isServing)
        XCTAssertEqual(credentials.opened, 0)

        controller.startPairing()
        XCTAssertEqual(controller.problem, .anotherCopy)
        await settle()
        XCTAssertTrue(servers.made.isEmpty)
    }

    func testPairingWaitsForTheLibrary() {
        let controller = makeController()
        controller.attach(FakeBridge())
        // Same main-actor turn: the bridge has not said it is ready.
        controller.startPairing()
        XCTAssertEqual(controller.problem, .notReady)
        XCTAssertTrue(servers.made.isEmpty)
    }

    func testANetworkFailureIsShownAndPairingEnds() async {
        servers.failsToStart = true
        let controller = makeController()
        controller.attach(FakeBridge())
        await settle()
        controller.startPairing()
        await waitUntil { controller.problem == .network }
        XCTAssertFalse(controller.isServing)
        XCTAssertFalse(controller.isPreparingInvite)
        XCTAssertNil(controller.invite)
    }

    func testStoppingClosesTheService() async {
        pairOnePhoneBefore()
        let controller = makeController()
        controller.attach(FakeBridge())
        await waitUntil { controller.isServing }
        controller.stop()
        XCTAssertFalse(controller.isServing)
        await waitUntil { self.servers.made.first?.stopped == 1 }
    }

    private var handler: RemoteRequestHandler? { servers.made.last?.handler }

    private func code(of controller: RemoteHostController) -> String? {
        controller.invite.flatMap { PairingInvite(url: $0.url)?.code }
    }

    func testClosingOneViewLeavesTheWindowAnotherViewOpened() async {
        let controller = makeController()
        controller.attach(FakeBridge())
        await settle()
        let sheet = UUID(), popover = UUID()
        controller.startPairing(owner: sheet)
        await waitUntil { controller.invite != nil }
        // The popover, listing phones, goes away without having paired.
        controller.cancelPairing(owner: popover)
        XCTAssertNotNil(controller.invite)
        XCTAssertTrue(handler?.gate.isWindowOpen == true)
        controller.cancelPairing(owner: sheet)
        XCTAssertNil(controller.invite)
        XCTAssertFalse(handler?.gate.isWindowOpen == true)
    }

    func testAPhonePairedBeforePairingAgainClosesTheCode() async throws {
        pairOnePhoneBefore()
        let controller = makeController()
        controller.attach(FakeBridge())
        await waitUntil { controller.isServing }
        controller.startPairing()
        await waitUntil { controller.invite != nil }
        let code = try XCTUnwrap(code(of: controller))
        // Same device id: the app was reinstalled and its key kept.
        let reply = await handler?.handle(.pair(PairRequest(code: code, deviceName: "新 iPhone", deviceModel: "iPhone")), from: Fixture.device.id)
        guard case .json = reply else { return XCTFail("pair") }
        await waitUntil { controller.invite == nil }
        XCTAssertEqual(controller.justPaired, "新 iPhone")
    }

    func testWrongCodesThatCloseTheWindowShowItAsExpired() async throws {
        let controller = makeController()
        controller.attach(FakeBridge())
        await settle()
        controller.startPairing()
        await waitUntil { controller.invite != nil }
        for _ in 0..<PairingGate.maxWrongAttempts {
            _ = await handler?.handle(.pair(PairRequest(code: "WRONGWRONG22", deviceName: "x", deviceModel: "y")), from: "stranger")
        }
        await waitUntil { controller.inviteExpired }
        XCTAssertNil(controller.invite)
    }

    func testAMissedLastSeenSaveDoesNotHideTheCode() async throws {
        pairOnePhoneBefore()
        let controller = makeController()
        controller.attach(FakeBridge())
        await waitUntil { controller.isServing }
        controller.startPairing()
        await waitUntil { controller.invite != nil }
        credentials.store.failsWrites = true
        // A paired phone says hello: its last-seen time is saved, and fails.
        _ = await handler?.handle(.hello(Hello(appVersion: "1", deviceName: "p", deviceModel: "m", decoders: [])), from: Fixture.device.id)
        await settle()
        XCTAssertNil(controller.problem)
        XCTAssertNotNil(controller.invite)
    }

    func testARemovalTheKeychainDidNotTakeIsSaidSo() async {
        pairOnePhoneBefore()
        let controller = makeController()
        controller.attach(FakeBridge())
        await waitUntil { controller.isServing }
        credentials.store.failsWrites = true
        controller.forget(Fixture.device.id)
        await waitUntil { controller.problem != nil }
        XCTAssertEqual(controller.problem, .removalNotSaved)
        XCTAssertEqual(KeychainHostStore(credentials: credentials.store).load().map(\.id), [Fixture.device.id],
                       "the Keychain still has it, which is why the person is told")
        // Removing it again, with the Keychain back, saves and clears it.
        credentials.store.failsWrites = false
        controller.forget(Fixture.device.id)
        await waitUntil { controller.problem == nil }
        XCTAssertEqual(KeychainHostStore(credentials: credentials.store).load(), [])
    }

    func testTheQRCodeIsMade() {
        let image = RemoteQRCode.image(for: "moongate://pair?d=abc")
        XCTAssertNotNil(image)
        XCTAssertGreaterThan(image?.width ?? 0, 100)
    }
}
