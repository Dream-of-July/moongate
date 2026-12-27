import Foundation
import IrohLib
import MoongateRemoteCore
import MoongateRemoteDevHost
@testable import MoongateRemoteKit
import XCTest

final class ConnectionFailureLogTests: XCTestCase {
    func testConcurrentFailuresLogOnceAndDoNotExposeRawError() async {
        let log = CapturedFailureLog()
        let directory = URL(fileURLWithPath: ".", isDirectory: true)
        let source = FolderSource(root: directory, hostName: "test", cacheDir: directory)
        let handler = RemoteRequestHandler(source: source, gate: PairingGate(store: MemoryDeviceStore()))
        let server = RemoteServer(secretKey: Data(), handler: handler, log: { log.append($0) })
        let error = NSError(domain: "test", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "192.0.2.11:1234 peer=synthetic-full-peer-id"
        ])

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask { await server.serve(FailedIncoming(error)) }
            }
        }

        XCTAssertEqual(log.lines.count, 1)
        XCTAssertFalse(log.lines.joined().contains("192.0.2.11"))
        XCTAssertFalse(log.lines.joined().contains("synthetic-full-peer-id"))
    }

    func testHandshakeFailuresHaveIndependentTenMinuteWindowsAndCounts() async {
        let log = CapturedFailureLog()
        let clock = FailureClock()
        let directory = URL(fileURLWithPath: ".", isDirectory: true)
        let source = FolderSource(root: directory, hostName: "test", cacheDir: directory)
        let handler = RemoteRequestHandler(source: source, gate: PairingGate(store: MemoryDeviceStore()))
        let server = RemoteServer(secretKey: Data(), handler: handler,
                                  uploadIdleSeconds: VideoUpload.idleSeconds,
                                  failureLogNow: { clock.now }, log: { log.append($0) })
        let auth = HandshakeError(.internal, "TransportError { code: PROTOCOL_VIOLATION, reason: \"authentication failed\", addr: 192.0.2.12:443 }")
        let otherPeer = HandshakeError(.internal, "TransportError { code: PROTOCOL_VIOLATION, reason: \"authentication failed\", peer: synthetic-full-peer-id }")
        let protocolViolation = HandshakeError(.internal, "TransportError { code: PROTOCOL_VIOLATION, reason: \"unexpected frame\" }")
        let timeout = HandshakeError(.internal, "TimedOut")
        let alpn = HandshakeError(.alpn, "ALPN address: 192.0.2.13:443")

        await server.serve(FailedIncoming(auth, duringHandshake: true))
        XCTAssertEqual(log.lines, ["连接失败：PROTOCOL_VIOLATION (authentication failed)（1 次）"])
        clock.now = 30
        await server.serve(FailedIncoming(otherPeer, duringHandshake: true))
        await server.serve(FailedIncoming(timeout, duringHandshake: true))
        await server.serve(FailedIncoming(protocolViolation, duringHandshake: true))
        await server.serve(FailedIncoming(alpn, duringHandshake: true))
        XCTAssertEqual(log.lines, [
            "连接失败：PROTOCOL_VIOLATION (authentication failed)（1 次）",
            "连接失败：TimedOut（1 次）",
            "连接失败：PROTOCOL_VIOLATION（1 次）",
            "连接失败：iroh.alpn（1 次）",
        ])

        clock.now = 599
        await server.serve(FailedIncoming(auth, duringHandshake: true))
        XCTAssertEqual(log.lines.count, 4)
        clock.now = 600
        await server.serve(FailedIncoming(auth, duringHandshake: true))
        await server.serve(FailedIncoming(timeout, duringHandshake: true))
        XCTAssertEqual(log.lines.count, 5)
        XCTAssertEqual(log.lines.last, "连接失败：PROTOCOL_VIOLATION (authentication failed)（3 次）")

        clock.now = 630
        await server.serve(FailedIncoming(timeout, duringHandshake: true))
        XCTAssertEqual(log.lines.last, "连接失败：TimedOut（2 次）")
        clock.now = 1199
        await server.serve(FailedIncoming(otherPeer, duringHandshake: true))
        XCTAssertEqual(log.lines.count, 6)
        clock.now = 1200
        await server.serve(FailedIncoming(auth, duringHandshake: true))
        XCTAssertEqual(log.lines.last, "连接失败：PROTOCOL_VIOLATION (authentication failed)（2 次）")
        XCTAssertFalse(log.lines.joined().contains("192.0.2."))
        XCTAssertFalse(log.lines.joined().contains("synthetic-full-peer-id"))
    }

    func testPairedPhoneCanConnectDuringRepeatedFailures() async throws {
        let log = CapturedFailureLog()
        let directory = URL(fileURLWithPath: ".", isDirectory: true)
        let source = FolderSource(root: directory, hostName: "test", cacheDir: directory)
        let gate = PairingGate(store: MemoryDeviceStore())
        let server = RemoteServer(secretKey: Data(), handler: RemoteRequestHandler(source: source, gate: gate),
                                  log: { log.append($0) })
        let options = EndpointOptions(preset: presetMinimal(), bindAddr: "127.0.0.1:0",
                                      alpns: [RemoteProtocol.alpn], relayMode: .disabled())
        let host = try await Endpoint.bind(options: options)
        let phone = try await Endpoint.bind(options: options)
        let hello = Hello(appVersion: "test", deviceName: "P", deviceModel: "P", decoders: [])
        _ = try gate.pair(code: gate.openWindow().code, deviceID: phone.id().description, name: "P", model: "P").get()
        let accept = Task {
            if let incoming = await host.acceptNext() { await server.serve(incoming) }
        }
        let error = HandshakeError(.internal, "TransportError { code: PROTOCOL_VIOLATION, reason: \"authentication failed\" }")
        let flood = Task {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<100 {
                    group.addTask { await server.serve(FailedIncoming(error, duringHandshake: true)) }
                }
            }
        }
        do {
            let address = try XCTUnwrap(host.boundSockets().first { $0.hasPrefix("127.0.0.1:") })
            let target = EndpointAddr(id: host.id(), relayUrl: nil, addresses: [address])
            let connection = try await withHardDeadline(8, "loopback") {
                try await phone.connect(addr: target, alpn: RemoteProtocol.alpn)
            }
            let client = RemoteClient(connection: connection, hostID: host.id().description)
            defer { client.close() }
            let first = try await client.hello(hello, within: 8)
            XCTAssertTrue(first.paired)
            await flood.value
            let second = try await client.hello(hello, within: 8)
            XCTAssertTrue(second.paired)
            XCTAssertEqual(log.lines.filter { $0.hasPrefix("连接失败：") }.count, 1)
            XCTAssertTrue(log.lines.contains { $0.contains(" 连上：") })
        } catch {
            try? await phone.close()
            try? await host.close()
            await flood.value
            await accept.value
            throw error
        }
        try await phone.close()
        try await host.close()
        await accept.value
    }
}

private final class CapturedFailureLog: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []
    func append(_ message: String) { lock.withLock { messages.append(message) } }
    var lines: [String] { lock.withLock { messages } }
}

private final class FailedIncoming: Incoming, @unchecked Sendable {
    private let error: Error
    private let duringHandshake: Bool
    init(_ error: Error, duringHandshake: Bool = false) {
        self.error = error
        self.duringHandshake = duringHandshake
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("test double only") }
    override func accept() async throws -> Accepting {
        if duringHandshake { return FailedAccepting(error) }
        throw error
    }
}

private final class FailedAccepting: Accepting, @unchecked Sendable {
    private let error: Error
    init(_ error: Error) {
        self.error = error
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("test double only") }
    override func connect() async throws -> Connection { throw error }
}

private final class HandshakeError: IrohError, @unchecked Sendable {
    private let category: IrohErrorKind
    private let detail: String
    init(_ category: IrohErrorKind, _ detail: String) {
        self.category = category
        self.detail = detail
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("test double only") }
    override func kind() -> IrohErrorKind { category }
    override func message() -> String { detail }
}

private final class FailureClock: @unchecked Sendable {
    var now: TimeInterval = 0
}
