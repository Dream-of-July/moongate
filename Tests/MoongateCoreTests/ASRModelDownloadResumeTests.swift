import XCTest
@testable import MoongateCore

/// The recognition model download against a stubbed server: no real network.
final class ASRModelDownloadResumeTests: XCTestCase {
    private var directory: URL!
    private var store: ASRModelStore!
    private var session: URLSession!
    private let payload = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 251) })
    private let etag = "\"model-v1\""
    private let cut = 70_000

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-asr-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = ASRModelStore(directoryURL: directory, availableCapacityProvider: { _ in 1 << 30 })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubModelServer.self]
        session = URLSession(configuration: configuration)
        StubModelServer.reset()
    }

    override func tearDownWithError() throws {
        session.invalidateAndCancel()
        StubModelServer.reset()
        try? FileManager.default.removeItem(at: directory)
    }

    func testDroppedDownloadContinuesWithARangeRequestAndAppends() async throws {
        let model = try makeModel()
        let installer = makeInstaller(model)
        let payload = payload, etag = etag, cut = cut

        // First attempt: the connection drops after `cut` bytes.
        StubModelServer.handler = { _ in
            .init(status: 200, headers: ["ETag": etag, "Content-Length": "\(payload.count)"],
                  body: payload.prefix(cut), failsAfterBody: true)
        }
        do {
            _ = try await installer.installModel(id: model.id) { _ in }
            XCTFail("a dropped connection must fail the attempt")
        } catch {}
        let kept = try Data(contentsOf: store.stagedURL(for: model))
        XCTAssertFalse(kept.isEmpty, "what arrived is kept for the next attempt")
        XCTAssertEqual(kept, payload.prefix(kept.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.installedURL(for: model).path))

        // Second attempt: only the rest is asked for and appended.
        StubModelServer.handler = { request in
            guard let range = request.value(forHTTPHeaderField: "Range"),
                  range.hasPrefix("bytes="), range.hasSuffix("-"),
                  let start = Int(range.dropFirst("bytes=".count).dropLast()) else {
                return .init(status: 200, headers: ["ETag": etag], body: payload)
            }
            return .init(
                status: 206,
                headers: ["ETag": etag, "Content-Range": "bytes \(start)-\(payload.count - 1)/\(payload.count)"],
                body: payload.suffix(from: start)
            )
        }
        let progress = ProgressLog()
        let status = try await installer.installModel(id: model.id) { progress.append($0) }

        XCTAssertEqual(status.state, .installed)
        XCTAssertEqual(try Data(contentsOf: store.installedURL(for: model)), payload)
        let resumed = try XCTUnwrap(StubModelServer.requests.last)
        XCTAssertEqual(resumed.value(forHTTPHeaderField: "Range"), "bytes=\(kept.count)-")
        XCTAssertEqual(resumed.value(forHTTPHeaderField: "If-Range"), etag)
        XCTAssertEqual(progress.firstCompleted, Double(kept.count),
                       "progress continues where the last attempt stopped")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.stagedURL(for: model).path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: ASRModelDownloadResumeInfo.url(forPartialFile: store.stagedURL(for: model)).path
        ))
    }

    func testServerAnsweringWithTheWholeFileRestartsInsteadOfAppending() async throws {
        let model = try makeModel()
        try writePartial(model, bytes: payload.prefix(cut), validator: etag)
        let payload = payload
        // 200 instead of 206: the range was ignored (or the file changed).
        StubModelServer.handler = { _ in .init(status: 200, headers: ["ETag": "\"model-v2\""], body: payload) }

        let status = try await makeInstaller(model).installModel(id: model.id) { _ in }

        XCTAssertEqual(status.state, .installed)
        XCTAssertEqual(try Data(contentsOf: store.installedURL(for: model)), payload)
        XCTAssertEqual(StubModelServer.requests.count, 1)
        XCTAssertEqual(StubModelServer.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=\(cut)-")
    }

    func testPartialAnswerForAnotherFileIsDroppedAndTheDownloadStartsOver() async throws {
        let model = try makeModel()
        try writePartial(model, bytes: payload.prefix(cut), validator: etag)
        let payload = payload, cut = cut
        StubModelServer.handler = { request in
            if request.value(forHTTPHeaderField: "Range") != nil {
                // A 206 for a file of another size: these bytes do not fit the partial file.
                return .init(
                    status: 206,
                    headers: ["Content-Range": "bytes \(cut)-\(payload.count + 9)/\(payload.count + 10)"],
                    body: Data(repeating: 0, count: 16)
                )
            }
            return .init(status: 200, headers: [:], body: payload)
        }

        let status = try await makeInstaller(model).installModel(id: model.id) { _ in }

        XCTAssertEqual(status.state, .installed)
        XCTAssertEqual(try Data(contentsOf: store.installedURL(for: model)), payload)
        XCTAssertEqual(StubModelServer.requests.map { $0.value(forHTTPHeaderField: "Range") },
                       ["bytes=\(cut)-", nil])
    }

    func testRangeTheServerCannotSatisfyStartsOver() async throws {
        let model = try makeModel()
        try writePartial(model, bytes: payload.prefix(cut), validator: etag)
        let payload = payload
        StubModelServer.handler = { request in
            request.value(forHTTPHeaderField: "Range") != nil
                ? .init(status: 416, headers: [:], body: Data())
                : .init(status: 200, headers: [:], body: payload)
        }

        let status = try await makeInstaller(model).installModel(id: model.id) { _ in }

        XCTAssertEqual(status.state, .installed)
        XCTAssertEqual(try Data(contentsOf: store.installedURL(for: model)), payload)
    }

    func testPartialFileWithoutResumeInfoIsNotTrusted() async throws {
        let model = try makeModel()
        try Data(repeating: 7, count: cut).write(to: store.stagedURL(for: model))
        let payload = payload
        StubModelServer.handler = { _ in .init(status: 200, headers: [:], body: payload) }

        let status = try await makeInstaller(model).installModel(id: model.id) { _ in }

        XCTAssertEqual(status.state, .installed)
        XCTAssertNil(StubModelServer.requests.first?.value(forHTTPHeaderField: "Range"))
    }

    func testResumedFileWithAWrongHashStillFailsAndLeavesNothingBehind() async throws {
        let model = try makeModel()
        try writePartial(model, bytes: payload.prefix(cut), validator: etag)
        let payload = payload, cut = cut, etag = etag
        // The right length, the wrong bytes.
        StubModelServer.handler = { _ in
            .init(
                status: 206,
                headers: ["ETag": etag, "Content-Range": "bytes \(cut)-\(payload.count - 1)/\(payload.count)"],
                body: Data(repeating: 0, count: payload.count - cut)
            )
        }

        do {
            _ = try await makeInstaller(model).installModel(id: model.id) { _ in }
            XCTFail("a file with the wrong hash must not be installed")
        } catch let error as ASRModelInstallerError {
            guard case .hashMismatch(let modelID, let expected, _) = error else {
                return XCTFail("expected hashMismatch, got \(error)")
            }
            XCTAssertEqual(modelID, model.id)
            XCTAssertEqual(expected, model.sha256)
        }
        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: store.installedURL(for: model).path))
        XCTAssertFalse(fm.fileExists(atPath: store.stagedURL(for: model).path))
        XCTAssertFalse(fm.fileExists(
            atPath: ASRModelDownloadResumeInfo.url(forPartialFile: store.stagedURL(for: model)).path
        ))
    }

    func testCancelledDownloadKeepsNoPartialFile() async throws {
        let model = try makeModel()
        let payload = payload, cut = cut
        StubModelServer.handler = { _ in
            .init(status: 200, headers: [:], body: payload.prefix(cut), hangsAfterBody: true)
        }
        let installer = makeInstaller(model)
        let started = expectation(description: "bytes arrived")
        started.assertForOverFulfill = false
        let run = Task {
            try await installer.installModel(id: model.id) { progress in
                if (progress.completedUnits ?? 0) > 0 { started.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 20)

        run.cancel()

        do {
            _ = try await run.value
            XCTFail("a cancelled download must throw")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.stagedURL(for: model).path))
    }

    func testDeletingAModelAlsoRemovesItsPartialDownload() throws {
        let model = try makeModel()
        try writePartial(model, bytes: payload.prefix(cut), validator: etag)

        try store.delete(model: model)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    // MARK: Helpers

    private func makeModel() throws -> ASRModelInfo {
        let source = directory.appendingPathComponent("hash-source.bin")
        try payload.write(to: source)
        let sha = try ASRModelStore.sha256(of: source)
        try FileManager.default.removeItem(at: source)
        return try ASRModelInfo(
            id: "whisper.cpp:test-resume",
            displayName: "Resume test",
            fileName: "ggml-resume-test.bin",
            downloadURL: XCTUnwrap(URL(string: "https://models.invalid/ggml-resume-test.bin")),
            sizeBytes: Int64(payload.count),
            sha256: sha,
            memoryRequiredMB: 64,
            license: "MIT",
            sourceDescription: "fixture"
        )
    }

    private func makeInstaller(_ model: ASRModelInfo) -> ASRModelInstaller {
        ASRModelInstaller(
            manifest: ASRModelManifest(models: [model]),
            store: store,
            downloader: URLSessionASRModelDownloadClient(session: session)
        )
    }

    private func writePartial(_ model: ASRModelInfo, bytes: Data, validator: String?) throws {
        let staged = store.stagedURL(for: model)
        try bytes.write(to: staged)
        let info = ASRModelDownloadResumeInfo(validator: validator, totalBytes: model.sizeBytes)
        try JSONEncoder().encode(info).write(to: ASRModelDownloadResumeInfo.url(forPartialFile: staged))
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ASRProgress] = []

    func append(_ event: ASRProgress) {
        lock.lock(); events.append(event); lock.unlock()
    }

    var firstCompleted: Double? {
        lock.lock(); defer { lock.unlock() }
        return events.first?.completedUnits
    }
}

/// Answers every request of the test session from `handler` and records the requests.
private final class StubModelServer: URLProtocol, @unchecked Sendable {
    struct Answer {
        var status: Int
        var headers: [String: String]
        var body: Data
        /// The connection drops after the body instead of ending cleanly.
        var failsAfterBody = false
        /// The connection stays open after the body until the request is cancelled.
        var hangsAfterBody = false
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedHandler: (@Sendable (URLRequest) -> Answer)?
    nonisolated(unsafe) private static var storedRequests: [URLRequest] = []

    static var handler: (@Sendable (URLRequest) -> Answer)? {
        get { lock.lock(); defer { lock.unlock() }; return storedHandler }
        set { lock.lock(); storedHandler = newValue; lock.unlock() }
    }

    static var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return storedRequests
    }

    static func reset() {
        lock.lock(); storedHandler = nil; storedRequests = []; lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.storedRequests.append(request)
        let handler = Self.storedHandler
        Self.lock.unlock()
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let answer = handler(request)
        let response = HTTPURLResponse(
            url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !answer.body.isEmpty { client?.urlProtocol(self, didLoad: answer.body) }
        if answer.failsAfterBody {
            // A moment later, as on a real connection: the bytes sent so far get read first.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [self] in
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
        } else if !answer.hangsAfterBody {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
