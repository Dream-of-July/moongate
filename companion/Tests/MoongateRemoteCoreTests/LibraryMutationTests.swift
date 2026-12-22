import XCTest
@testable import MoongateRemoteCore

final class LibraryMutationTests: XCTestCase {
    func testFourHelloCombinations() throws {
        enum OldCapability: String, Codable { case library, subtitles, covers, events, add, control }
        struct OldReply: Decodable { let capabilities: Set<OldCapability> }
        struct OldHello: Decodable { let protocolVersion: Int; let decoders: [String] }
        let first = HostCapability.firstRelease
        let all = BetaFeatures.capabilities
        for recentPhone in [false, true] {
            let encoded = recentPhone
                ? try RemoteJSON.encoder.encode(Hello(appVersion: "2", deviceName: "P", deviceModel: "P", decoders: []))
                : Data(#"{"protocolVersion":1,"appVersion":"1","deviceName":"P","deviceModel":"P","decoders":[]}"#.utf8)
            for recentHost in [false, true] {
                let offered: Set<HostCapability>
                if recentHost {
                    offered = try RemoteJSON.decoder.decode(Hello.self, from: encoded).understood(all)
                } else {
                    XCTAssertEqual(try RemoteJSON.decoder.decode(OldHello.self, from: encoded).protocolVersion, 1)
                    offered = first
                }
                let reply = try RemoteJSON.encoder.encode(HelloReply(hostName: "M", hostVersion: "1", capabilities: offered, paired: true))
                if !recentPhone {
                    XCTAssertEqual(try RemoteJSON.decoder.decode(OldReply.self, from: reply).capabilities.count, 6)
                }
                let decoded = try RemoteJSON.decoder.decode(HelloReply.self, from: reply)
                XCTAssertEqual(decoded.capabilities, recentPhone && recentHost ? all : first)
                for name in ["removeItem", "upload"] {
                    XCTAssertEqual(decoded.capabilities.map(\.rawValue).contains(name), recentHost && recentPhone)
                    XCTAssertFalse(BetaFeatures.expectedCapabilities.map(\.rawValue).contains(name))
                }
            }
        }
    }
}

private final class MutationSource: RemoteHostSource, @unchecked Sendable {
    let hostName = "test"
    let hostVersion = "1"
    var capabilities: Set<HostCapability> = [.removeItem, .upload]
    var result = RemoveItemReply.completed
    var didRemove: () -> Void = {}
    var moves = 0
    var imports = [String]()
    var space: @Sendable (URL) throws -> Int64 = { _ in Int64.max }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    func librarySnapshot() async throws -> LibrarySnapshot { .init(revision: "", items: []) }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func file(id: String) async throws -> ServedFile { throw VideoUpload.invalidVideo }
    func subtitles(itemID: String) async throws -> RemoteSubtitles { throw VideoUpload.invalidVideo }
    func cover(itemID: String, maxPixelWidth: Int) async throws -> Data { Data() }

    func remove(_ request: RemoveItemRequest, device: PairedDevice, check: @escaping PairingCheck) async throws -> RemoveItemReply {
        try check()
        moves += 1
        didRemove()
        return result
    }

    func upload(_ upload: VideoUpload, device: PairedDevice) async throws -> UploadReply {
        guard upload.request.fileName.hasSuffix(".mp4") else { throw VideoUpload.invalidVideo }
        if upload.request.transcribe { try upload.request.approve([.cloudRecognition], service: "Fixture") }
        return try await upload.receive(in: root, space: space) { file in
            XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3]))
            XCTAssertNotEqual(file.lastPathComponent, upload.request.fileName)
            imports.append(upload.request.fileName)
            return UploadReply(itemID: upload.itemID.uuidString)
        }
    }
}

private actor Body {
    private var chunks: [Data]
    init(_ chunks: [Data]) { self.chunks = chunks }
    func next() -> Data { chunks.isEmpty ? Data() : chunks.removeFirst() }
}

final class VideoTransferTests: XCTestCase {
    private let source = MutationSource()
    private let device = PairedDevice(id: "test", name: "P", model: "P", pairedAt: Date(timeIntervalSince1970: 15))
    private lazy var gate = PairingGate(store: MemoryDeviceStore([device]))
    private lazy var receipts = source.root.appendingPathComponent("receipts")
    private lazy var handler = RemoteRequestHandler(source: source, gate: gate, receiptDirectory: receipts)
    private var folder: URL { source.root.appendingPathComponent(".moongate-uploads") }
    private let request = UploadRequest(fileName: "test.mp4", byteCount: 3)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: source.root.path) { try FileManager.default.removeItem(at: source.root) }
    }

    private func upload(_ request: UploadRequest, chunks: [Data] = [Data([1, 2]), Data([3])]) async -> RemoteReply {
        let body = Body(chunks)
        return await handler.handleUpload(request, from: device.id, ready: {}, read: { _ in await body.next() })
    }

    private func removal(_ request: RemoveItemRequest) async throws -> RemoveItemReply {
        switch await handler.handle(.removeItem(request), from: device.id) {
        case .json(let data): return try RemoteJSON.decoder.decode(RemoveItemReply.self, from: data)
        case .failure(let failure): throw failure
        default: throw VideoUpload.invalidVideo
        }
    }

    private func failure(_ reply: RemoteReply, _ expected: RemoteFailure.Code, file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let error) = reply else { return XCTFail("unexpected success", file: file, line: line) }
        XCTAssertEqual(error.code, expected, file: file, line: line)
    }

    func testUnpairedRevokedAndReplacedPairingAndUnsupported() async throws {
        let remove = RemoveItemRequest(itemID: "one")
        failure(await handler.handle(.removeItem(.init(itemID: "../another")), from: device.id), .badRequest)
        failure(await handler.handle(.removeItem(remove), from: "stranger"), .notPaired)
        failure(await handler.handleUpload(request, from: "stranger", ready: { XCTFail() }, read: { _ in Data() }), .notPaired)
        source.capabilities = []
        failure(await handler.handle(.removeItem(remove), from: device.id), .unsupported)
        failure(await upload(request), .unsupported)
        source.capabilities = [.removeItem, .upload]
        gate.forget(device.id)
        failure(await handler.handle(.removeItem(remove), from: device.id), .notPaired)
        failure(await upload(request), .notPaired)
        XCTAssertEqual(source.moves, 0)
        let id = device.id
        let gate = self.gate
        let pair = {
            _ = gate.pair(code: gate.openWindow().code, deviceID: id, name: "P", model: "P")
        }
        pair()
        source.didRemove = { gate.forget(id); pair() }
        failure(await handler.handle(.removeItem(remove), from: id), .notPaired)
        XCTAssertEqual(source.moves, 1)
        let revoked = await handler.handleUpload(request, from: id, ready: {}) { _ in
            gate.forget(id)
            pair()
            return Data([1, 2, 3])
        }
        failure(revoked, .notPaired)
        XCTAssertTrue(source.imports.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testConcurrentAndPersistedRemovalReplaysAllOutcomes() async throws {
        for reply in [RemoveItemReply.completed, .busy, .missing, .partialFailure(.init(.hostError, "部分失败"))] {
            let remove = RemoveItemRequest(itemID: "item")
            let before = source.moves
            source.result = reply
            _ = handler
            async let a = removal(remove)
            async let b = removal(remove)
            let both = try await [a, b]
            XCTAssertEqual(both, [reply, reply])
            handler = RemoteRequestHandler(source: source, gate: gate, receiptDirectory: receipts)
            let retry = try await removal(remove)
            XCTAssertEqual(retry, reply)
            let other = RemoveItemRequest(itemID: "different", requestID: remove.requestID)
            failure(await handler.handle(.removeItem(other), from: device.id), .badRequest)
            XCTAssertEqual(source.moves, before + 1)
        }
    }

    func testLengthAndSpaceFailuresCleanUpAndPermitRetry() async throws {
        for count: Int64 in [-1, 0, UploadRequest.maximumBytes + 1, .max] {
            failure(await upload(.init(fileName: "x.mp4", byteCount: count)), .outOfRange)
        }
        failure(await upload(.init(fileName: "x.txt", byteCount: 3)), .badRequest)
        failure(await upload(.init(fileName: "../", byteCount: 3)), .badRequest)
        failure(await upload(request, chunks: [Data([1, 2])]), .badRequest)
        failure(await upload(request, chunks: [Data([1, 2, 3]), Data([4])]), .badRequest)
        failure(await upload(request, chunks: [Data([1, 2, 3, 4])]), .badRequest)
        source.space = { _ in VideoUpload.reserveBytes + 2 }
        failure(await upload(request), .refused)
        source.space = { _ in Int64.max }
        XCTAssertTrue(source.imports.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        guard case .json = await upload(request) else { return XCTFail("retry") }
        XCTAssertEqual(source.imports, ["test.mp4"])
    }

    func testSanitizedDisplayNamesAndPersistentIdempotency() async throws {
        for name in ["../A.mp4", "/tmp/A.mp4", "..\\folder\\A.mp4"] {
            let request = UploadRequest(fileName: name, byteCount: 3)
            guard case .json(let data) = await upload(request) else { return XCTFail("admission") }
            handler = RemoteRequestHandler(source: source, gate: gate, receiptDirectory: receipts)
            let replay = await handler.handleUpload(request, from: device.id, ready: { XCTFail("sent ready") }, read: { _ in XCTFail(); return Data() })
            guard case .json(let retry) = replay else { return XCTFail("replay") }
            XCTAssertEqual(try RemoteJSON.decoder.decode(UploadReply.self, from: data), try RemoteJSON.decoder.decode(UploadReply.self, from: retry))
            failure(await upload(.init(fileName: "B.mp4", byteCount: 3, requestID: request.requestID)), .badRequest)
        }
        XCTAssertEqual(source.imports, ["A.mp4", "A.mp4", "A.mp4"])
    }

    func testPaidPlanNamesStepsAndServiceBeforeAnyBytes() async throws {
        var paid = UploadRequest(fileName: "a.mp4", byteCount: 3, transcribe: true)
        let refused = await handler.handleUpload(paid, from: device.id, ready: { XCTFail() }, read: { _ in XCTFail(); return Data() })
        guard case .failure(let error) = refused else { return XCTFail() }
        XCTAssertEqual(error.code, .needsPaidConfirmation)
        XCTAssertEqual(error.paidSteps, [.cloudRecognition])
        XCTAssertEqual(error.paidService, "Fixture")
        paid.paidStepsConfirmed = true
        paid.confirmedPaidSteps = [.translation]
        failure(await upload(paid), .needsPaidConfirmation)
        paid.confirmedPaidSteps = [.cloudRecognition]
        paid.confirmedPaidService = "Other"
        failure(await upload(paid), .needsPaidConfirmation)
        paid.confirmedPaidService = "Fixture"
        guard case .json = await upload(paid) else { return XCTFail() }
        XCTAssertEqual(source.imports.count, 1)
    }

    func testOneUploadPerDeviceAndCancellation() async throws {
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let task = Task { [handler, request, device] in
            await handler.handleUpload(request, from: device.id, ready: { signal.yield(()) }) { _ in
                try await Task.sleep(for: .seconds(10))
                return Data()
            }
        }
        for await _ in ready { break }
        failure(await handler.handle(.removeItem(.init(itemID: "one", requestID: request.requestID)), from: device.id), .badRequest)
        XCTAssertEqual(source.moves, 0)
        failure(await upload(.init(fileName: "other.mp4", byteCount: 3)), .refused)
        task.cancel()
        failure(await task.value, .hostError)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertTrue(source.imports.isEmpty)
    }

    func testRestartOnlyCleansHostPartialsNeverSymlinksOrOtherFiles() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = folder.appendingPathComponent(UUID().uuidString + ".part")
        let other = folder.appendingPathComponent("other.part")
        let link = folder.appendingPathComponent(UUID().uuidString + ".part")
        for url in [partial, other] { try Data([2]).write(to: url) }
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        VideoUpload.cleanInterrupted(in: source.root)
        XCTAssertFalse(fm.fileExists(atPath: partial.path))
        XCTAssertEqual(try Data(contentsOf: other), Data([2]))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), other.path)
    }

    func testStagingDirectorySymlinkIsNeverUsedOrCleaned() async throws {
        let fm = FileManager.default
        let outside = source.root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let sentinel = outside.appendingPathComponent(UUID().uuidString + ".part")
        try Data([9]).write(to: sentinel)
        try fm.createSymbolicLink(at: folder, withDestinationURL: outside)
        VideoUpload.cleanInterrupted(in: source.root)
        failure(await upload(request), .refused)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data([9]))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [sentinel.lastPathComponent])
    }
}
