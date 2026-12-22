import Foundation
import IrohLib
import MoongateRemoteCore
import MoongateRemoteDevHost
@testable import MoongateRemoteKit
import XCTest

final class UploadLoopbackTests: XCTestCase {
    private func loopback(idle: Double = VideoUpload.idleSeconds, _ test: (RemoteClient, URL, URL) async throws -> Void) async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let root = dir.appendingPathComponent("library")
        let cache = dir.appendingPathComponent("cache")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let video = dir.appendingPathComponent("sample.mp4")
        try Data(repeating: 23, count: RemoteProtocol.chunkSize * 5 + 17).write(to: video)
        let options = EndpointOptions(preset: presetMinimal(), bindAddr: "127.0.0.1:0",
                                      alpns: [RemoteProtocol.alpn], relayMode: .disabled())
        let host = try await Endpoint.bind(options: options)
        let phone = try await Endpoint.bind(options: options)
        let source = DemoTaskSource(base: FolderSource(root: root, hostName: "test", cacheDir: cache))
        let gate = PairingGate(store: MemoryDeviceStore())
        let server = RemoteServer(secretKey: Data(), handler: RemoteRequestHandler(source: source, gate: gate),
                                  uploadIdleSeconds: idle, log: { _ in })
        let accept = Task {
            if let incoming = await host.acceptNext() { await server.serve(incoming) }
        }
        do {
            let address = try XCTUnwrap(host.boundSockets().first { $0.hasPrefix("127.0.0.1:") })
            let target = EndpointAddr(id: host.id(), relayUrl: nil, addresses: [address])
            let connection = try await withHardDeadline(8, "loopback") {
                try await phone.connect(addr: target, alpn: RemoteProtocol.alpn)
            }
            let client = RemoteClient(connection: connection, hostID: host.id().description)
            defer { client.close() }
            let hello = try await client.hello(Hello(appVersion: "test", deviceName: "P", deviceModel: "P", decoders: []))
            XCTAssertTrue(hello.capabilities.isSuperset(of: [.upload, .removeItem]))
            XCTAssertFalse(hello.paired)
            _ = try await client.pair(PairRequest(code: gate.openWindow().code, deviceName: "P", deviceModel: "P"))
            try await test(client, video, cache.appendingPathComponent(".moongate-uploads"))
        } catch {
            try? await phone.close()
            try? await host.close()
            throw error
        }
        try await phone.close()
        try await host.close()
        await accept.value
    }

    func testSuccessfulUploadRetryAndRemoval() async throws {
        try await loopback { client, video, staging in
            let id = UUID()
            let first = try await client.upload(fileURL: video, requestID: id)
            let retry = try await client.upload(fileURL: video, requestID: id) { _, _ in XCTFail("replayed body") }
            XCTAssertEqual(first, retry)
            let listed = try await client.library()
            XCTAssertEqual(listed.items.map(\.id), [first.itemID])
            XCTAssertEqual(listed.items.first?.title, video.lastPathComponent)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
            let remove = RemoveItemRequest(itemID: first.itemID)
            let result = try await client.remove(remove)
            let replay = try await client.remove(remove)
            let missing = try await client.remove(.init(itemID: first.itemID))
            XCTAssertEqual(result, .completed)
            XCTAssertEqual(replay, result)
            XCTAssertEqual(missing, .missing)
        }
    }

    func testCancelledMidStreamLeavesNoItemAndConnectionCanRetry() async throws {
        try await loopback { client, video, staging in
            let id = UUID()
            let attempt = Task {
                try await client.upload(fileURL: video, requestID: id) { sent, total in
                    XCTAssertLessThan(sent, total)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            do { _ = try await attempt.value; XCTFail("unexpected receipt") } catch is CancellationError {}
            for _ in 0..<100 {
                if try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
            let listed = try await client.library()
            XCTAssertTrue(listed.items.isEmpty)
            _ = try await client.upload(fileURL: video, requestID: id)
        }
    }

    func testShortLongAndIdleBodyNeverProduceAnAdmission() async throws {
        try await loopback(idle: 0.4) { client, _, staging in
            for length in [2, 4, 0] {
                let stream = try await client.connection.openBi()
                let request = UploadRequest(fileName: "fixture.mp4", byteCount: 3)
                let writer = stream.send()
                try await writer.writeAll(buf: Frame.encode(RemoteRequest.upload(request)))
                let reader = FrameReader(stream.recv())
                let ready = try await reader.header()
                XCTAssertEqual(ready.byteCount, 3)
                if length > 0 {
                    try await writer.writeAll(buf: Data(repeating: 0, count: length))
                    try await writer.finish()
                }
                do {
                    _ = try await withHardDeadline(4, "failure") { try await reader.header() }
                    XCTFail("admitted an invalid body")
                } catch let error as RemoteFailure {
                    XCTAssertEqual(error.code, length == 0 ? .refused : .badRequest)
                    if length == 0 { XCTAssertTrue(error.message.contains("超时")) }
                }
                try? await writer.reset(errorCode: 1)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
            }
            let snapshot = try await client.library()
            XCTAssertTrue(snapshot.items.isEmpty)
        }
    }

    func testUnpairWhileIdleDiscardsPartialAndRefusesStream() async throws {
        try await loopback { client, _, staging in
            let stream = try await client.connection.openBi()
            let writer = stream.send()
            try await writer.writeAll(buf: Frame.encode(RemoteRequest.upload(.init(fileName: "a.mp4", byteCount: 4))))
            let reader = FrameReader(stream.recv())
            _ = try await reader.header()
            try await writer.writeAll(buf: Data([1]))
            try await client.unpair()
            do {
                _ = try await withHardDeadline(4, "unpair") { try await reader.header() }
                XCTFail("admitted after unpair")
            } catch let error as RemoteFailure { XCTAssertEqual(error.code, .notPaired) }
            try? await writer.reset(errorCode: 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
        }
    }
}
