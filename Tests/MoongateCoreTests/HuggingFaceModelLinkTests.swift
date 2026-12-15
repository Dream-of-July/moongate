import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// Adding a model from a Hugging Face link. Every request is answered by a stub in this
/// file and every model is a synthetic ggml header: nothing goes to the network.
final class HuggingFaceModelLinkTests: XCTestCase {
    private var directory: URL!
    private var session: URLSession!

    private let sha = String(repeating: "ab", count: 32)
    private let commit = String(repeating: "c", count: 40)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hf-link-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubHuggingFace.self]
        session = URLSession(configuration: configuration)
        StubHuggingFace.reset()
    }

    override func tearDownWithError() throws {
        StubHuggingFace.reset()
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Links

    func testLinksFromTheFilePageAndTheDownloadButtonAreAccepted() throws {
        let download = try XCTUnwrap(HuggingFaceModelLink.parse(
            "  https://huggingface.co/kotoba-tech/kotoba-whisper-v2.0-ggml/resolve/main/ggml-kotoba-whisper-v2.0-q5_0.bin?download=true\n"
        ))
        XCTAssertEqual(download.repository, "kotoba-tech/kotoba-whisper-v2.0-ggml")
        XCTAssertEqual(download.revision, "main")
        XCTAssertEqual(download.fileName, "ggml-kotoba-whisper-v2.0-q5_0.bin")
        XCTAssertEqual(
            download.resolveURL.absoluteString,
            "https://huggingface.co/kotoba-tech/kotoba-whisper-v2.0-ggml/resolve/main/ggml-kotoba-whisper-v2.0-q5_0.bin"
        )

        let page = try XCTUnwrap(HuggingFaceModelLink.parse("https://HuggingFace.co/org/repo/blob/main/models/ggml-x.bin"))
        XCTAssertEqual(page.resolveURL.absoluteString, "https://huggingface.co/org/repo/resolve/main/models/ggml-x.bin")
        XCTAssertEqual(page.fileName, "ggml-x.bin")

        let pullRequest = try XCTUnwrap(HuggingFaceModelLink.parse("https://huggingface.co/org/repo/resolve/refs%2Fpr%2F3/x.bin"))
        XCTAssertEqual(pullRequest.revision, "refs%2Fpr%2F3")
        XCTAssertEqual(
            pullRequest.pinned(toCommit: commit).resolveURL.absoluteString,
            "https://huggingface.co/org/repo/resolve/\(commit)/x.bin"
        )
    }

    func testOtherLinksAreRefused() {
        let refused = [
            "http://huggingface.co/org/repo/resolve/main/x.bin",
            "https://huggingface.co.example.com/org/repo/resolve/main/x.bin",
            "https://evilhuggingface.co/org/repo/resolve/main/x.bin",
            "https://huggingface.co@example.com/org/repo/resolve/main/x.bin",
            "https://user:pass@huggingface.co/org/repo/resolve/main/x.bin",
            "https://huggingface.co:8443/org/repo/resolve/main/x.bin",
            "https://hf.co/org/repo/resolve/main/x.bin",
            "https://huggingface.co/org/repo/resolve/main/x.bin?download=false",
            "https://huggingface.co/org/repo/resolve/main/x.bin?download=true&token=1",
            "https://huggingface.co/org/repo/resolve/main/x.bin?raw",
            "https://huggingface.co/org/repo/resolve/main/x.bin#top",
            "https://huggingface.co/org/repo/resolve/main/../x.bin",
            "https://huggingface.co/org/repo/resolve/main/%2e%2e/x.bin",
            "https://huggingface.co/org/repo/resolve/main/a%2Fx.bin",
            "https://huggingface.co/org/repo/resolve/main/x.gguf",
            "https://huggingface.co/org/repo/resolve/main/.bin",
            "https://huggingface.co/org/repo/tree/main/x.bin",
            "https://huggingface.co/org/repo/resolve/main/",
            "https://huggingface.co/org/repo",
            "https://huggingface.co/org/re po/resolve/main/x.bin",
            "huggingface.co/org/repo/resolve/main/x.bin",
            "",
        ]
        for text in refused {
            XCTAssertNil(HuggingFaceModelLink.parse(text), text)
        }
    }

    // MARK: - Size and checksum

    func testOneHeadRequestGivesTheSizeTheChecksumAndTheCommit() async throws {
        StubHuggingFace.handler = { [sha, commit] request in
            .init(status: 302, headers: [
                "Location": "https://cas-bridge.xethub.hf.co/xet-bridge-us/abc?sig=1",
                "X-Linked-ETag": "\"\(sha)\"",
                "X-Linked-Size": "52428800",
                "X-Repo-Commit": commit,
            ])
        }
        let link = try XCTUnwrap(HuggingFaceModelLink.parse("https://huggingface.co/org/repo/blob/main/ggml-fine.bin?download=true"))

        let metadata = try await client().metadata(for: link)

        XCTAssertEqual(metadata.sha256, sha)
        XCTAssertEqual(metadata.sizeBytes, 52_428_800)
        XCTAssertEqual(metadata.link.resolveURL.absoluteString, "https://huggingface.co/org/repo/resolve/\(commit)/ggml-fine.bin")
        XCTAssertEqual(metadata.modelID, "custom:" + sha.prefix(16))
        XCTAssertEqual(metadata.modelInfo.fileName, sha.prefix(16) + ".bin")
        XCTAssertEqual(metadata.modelInfo.displayName, "ggml-fine")
        XCTAssertEqual(metadata.modelInfo.sourceDescription, CustomASRModelSource.huggingFace.rawValue)

        let requests = StubHuggingFace.requests
        XCTAssertEqual(requests.count, 1, "the download host is not asked")
        XCTAssertEqual(requests.first?.httpMethod, "HEAD")
        XCTAssertEqual(requests.first?.url?.absoluteString, "https://huggingface.co/org/repo/resolve/main/ggml-fine.bin")
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "User-Agent"), "Moongate/0.9.5")
        XCTAssertEqual(requests.first?.timeoutInterval, 15)
    }

    func testARenamedRepositoryIsFollowedOnHuggingFaceItself() async throws {
        StubHuggingFace.handler = { [sha] request in
            if request.url?.path.hasPrefix("/old-org/") == true {
                return .init(status: 307, headers: ["Location": "/new-org/repo/resolve/main/x.bin"])
            }
            return .init(status: 302, headers: [
                "Location": "https://us.aws.cdn.hf.co/file",
                "X-Linked-ETag": "W/\"\(sha.uppercased())\"",
                "X-Linked-Size": "20000000",
            ])
        }
        let metadata = try await client().metadata(for: XCTUnwrap(HuggingFaceModelLink.parse(
            "https://huggingface.co/old-org/repo/resolve/main/x.bin"
        )))
        XCTAssertEqual(metadata.sha256, sha, "quotes, W/ and case are dropped")
        XCTAssertEqual(metadata.link.revision, "main", "no commit named: the link stays as it was")
        XCTAssertEqual(StubHuggingFace.requests.map { $0.url?.path }, [
            "/old-org/repo/resolve/main/x.bin",
            "/new-org/repo/resolve/main/x.bin",
        ])
    }

    func testRefusalsSayWhatWentWrong() async throws {
        let link = try XCTUnwrap(HuggingFaceModelLink.parse("https://huggingface.co/org/repo/resolve/main/x.bin"))
        let cases: [(StubHuggingFace.Answer, HuggingFaceLinkError)] = [
            (.init(status: 401, headers: ["X-Error-Code": "GatedRepo"]), .needsLogin),
            (.init(status: 403, headers: [:]), .needsLogin),
            (.init(status: 401, headers: ["X-Error-Code": "RepoNotFound"]), .notFound),
            (.init(status: 404, headers: ["X-Error-Code": "EntryNotFound"]), .notFound),
            (.init(status: 500, headers: [:]), .network),
            (.init(status: 302, headers: ["Location": "https://cdn.hf.co/f", "X-Linked-ETag": "\"abc123\"", "X-Linked-Size": "20000000"]), .noChecksum),
            (.init(status: 302, headers: ["Location": "https://cdn.hf.co/f", "X-Linked-ETag": "\"\(String(repeating: "g", count: 64))\"", "X-Linked-Size": "20000000"]), .noChecksum),
            (.init(status: 302, headers: ["Location": "https://cdn.hf.co/f", "X-Linked-ETag": "\"\(sha)\""]), .noChecksum),
            (.init(status: 200, headers: ["ETag": "\"\(sha)\"", "Content-Length": "20000000"]), .noChecksum),
            (.init(status: 302, headers: ["Location": "https://cdn.hf.co/f", "X-Linked-ETag": "\"\(sha)\"", "X-Linked-Size": "\(5 << 30)"]), .tooLarge),
            (.init(status: 302, headers: ["Location": "https://cdn.hf.co/f", "X-Linked-ETag": "\"\(sha)\"", "X-Linked-Size": "4096"]), .tooSmall),
            (.init(status: 301, headers: ["Location": "http://huggingface.co/org/repo/resolve/main/x.bin"]), .network),
        ]
        for (answer, expected) in cases {
            StubHuggingFace.reset()
            StubHuggingFace.handler = { _ in answer }
            do {
                _ = try await client().metadata(for: link)
                XCTFail("expected \(expected) for \(answer.status) \(answer.headers)")
            } catch {
                XCTAssertEqual(error as? HuggingFaceLinkError, expected, "\(answer.status) \(answer.headers)")
            }
        }

        // A redirect loop on the same host ends.
        StubHuggingFace.reset()
        StubHuggingFace.handler = { _ in .init(status: 307, headers: ["Location": "/org/repo/resolve/main/x.bin"]) }
        do {
            _ = try await client().metadata(for: link)
            XCTFail("a loop must end")
        } catch {
            XCTAssertEqual(error as? HuggingFaceLinkError, .network)
            XCTAssertEqual(StubHuggingFace.requests.count, HuggingFaceModelMetadataClient.maximumRedirects + 1)
        }

        XCTAssertEqual(SettingsView.linkMessageKey(for: HuggingFaceLinkError.needsLogin), L.Models.linkNeedsLogin)
        XCTAssertEqual(SettingsView.linkMessageKey(for: HuggingFaceLinkError.noChecksum), L.Models.linkNoChecksum)
        XCTAssertEqual(SettingsView.linkMessageKey(for: HuggingFaceLinkError.tooSmall), L.Models.importNotModel)
        XCTAssertEqual(SettingsView.linkMessageKey(for: URLError(.timedOut)), L.Models.linkNetwork)
    }

    // MARK: - Downloading

    func testALinkedModelDownloadContinuesIsCheckedAndListed() async throws {
        let file = modelFile(payloadBytes: 6_000)
        let digest = try sha256(file)
        let link = HuggingFaceModelLink(repository: "org/repo", revision: commit, filePath: "ggml-fine.bin")
        let metadata = HuggingFaceModelMetadata(link: link, sizeBytes: Int64(file.count), sha256: digest)
        let models = directory.appendingPathComponent("models", isDirectory: true)

        // An earlier attempt got the first 2 000 bytes.
        let staged = models.appendingPathComponent("custom/." + metadata.modelInfo.fileName + ".download")
        try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try file.prefix(2_000).write(to: staged)
        let info = ASRModelDownloadResumeInfo(validator: "\"v1\"", totalBytes: Int64(file.count))
        try JSONEncoder().encode(info).write(to: ASRModelDownloadResumeInfo.url(forPartialFile: staged))
        XCTAssertLessThan(
            HuggingFaceModelImporter.requiredFreeBytes(for: metadata, modelsDirectory: models),
            Int64(file.count),
            "the space needed counts only what is still to come"
        )

        StubHuggingFace.handler = { request in
            XCTAssertEqual(request.url, link.resolveURL, "downloads the file at the pinned commit")
            return .init(status: 206, headers: [
                "Content-Range": "bytes 2000-\(file.count - 1)/\(file.count)",
                "Content-Length": "\(file.count - 2_000)",
                "ETag": "\"v1\"",
            ], body: file.dropFirst(2_000))
        }

        let status = try await HuggingFaceModelImporter.install(
            metadata,
            modelsDirectory: models,
            downloader: URLSessionASRModelDownloadClient(session: session, hostPolicy: .huggingFace),
            availableCapacityProvider: { _ in 1 << 30 },
            now: Date(timeIntervalSince1970: 1_800_000_000),
            progress: { _ in }
        )

        XCTAssertEqual(StubHuggingFace.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=2000-")
        XCTAssertEqual(status.state, .installed)
        XCTAssertEqual(try Data(contentsOf: status.installedURL), file)
        let record = try XCTUnwrap(CustomASRModelRegistry(directoryURL: models.appendingPathComponent("custom")).load().first)
        XCTAssertEqual(record.id, metadata.modelID)
        XCTAssertEqual(record.source, .huggingFace)
        XCTAssertEqual(record.sourceURL, link.resolveURL.absoluteString)
        XCTAssertEqual(record.displayName, "ggml-fine")
        XCTAssertEqual(record.header.mels, 128)
        XCTAssertEqual(ASRModelLibrary.withAddedModels(directoryURL: models).installedPath(id: record.id), status.installedURL.path)
    }

    func testALinkedFileThatIsNotAModelIsDeletedAndNotListed() async throws {
        let notModel = Data(repeating: 0x41, count: 3_000)
        let metadata = HuggingFaceModelMetadata(
            link: HuggingFaceModelLink(repository: "org/repo", revision: "main", filePath: "x.bin"),
            sizeBytes: Int64(notModel.count),
            sha256: try sha256(notModel)
        )
        let models = directory.appendingPathComponent("models", isDirectory: true)
        StubHuggingFace.handler = { _ in .init(status: 200, headers: ["Content-Length": "\(notModel.count)"], body: notModel) }

        do {
            _ = try await HuggingFaceModelImporter.install(
                metadata,
                modelsDirectory: models,
                downloader: URLSessionASRModelDownloadClient(session: session, hostPolicy: .huggingFace),
                availableCapacityProvider: { _ in 1 << 30 },
                progress: { _ in }
            )
            XCTFail("not a model")
        } catch {
            XCTAssertEqual(error as? CustomASRModelError, .notAModel)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("custom/\(metadata.modelInfo.fileName)").path))
        XCTAssertTrue(CustomASRModelRegistry(directoryURL: models.appendingPathComponent("custom")).load().isEmpty)
    }

    func testADownloadLongerThanTheModelStopsAndLeavesNothing() async throws {
        let model = ASRModelInfo(
            id: "custom:1111111111111111", displayName: "x", fileName: "x.bin",
            downloadURL: URL(string: "https://huggingface.co/org/repo/resolve/main/x.bin")!, sizeBytes: 1_000, sha256: sha,
            memoryRequiredMB: 1, license: "", sourceDescription: "huggingface"
        )
        let destination = directory.appendingPathComponent(".x.bin.download")
        let client = URLSessionASRModelDownloadClient(session: session, hostPolicy: .huggingFace)

        // Says so up front.
        StubHuggingFace.handler = { _ in .init(status: 200, headers: ["Content-Length": "5000"], body: Data(count: 5_000)) }
        do {
            try await client.downloadModel(model, to: destination, progress: { _ in })
            XCTFail("longer than the model")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        // Says nothing, and keeps sending.
        StubHuggingFace.handler = { _ in .init(status: 200, headers: [:], body: Data(count: 300_000)) }
        do {
            try await client.downloadModel(model, to: destination, progress: { _ in })
            XCTFail("longer than the model")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "what came is not this file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ASRModelDownloadResumeInfo.url(forPartialFile: destination).path))
    }

    func testModelDownloadsUseHTTPSAndLinkedOnesOnlyHuggingFaceHosts() async throws {
        let policy = ModelDownloadHostPolicy.huggingFace
        for allowed in ["https://huggingface.co/a", "https://cdn-lfs-us-1.huggingface.co/a", "https://us.aws.cdn.hf.co/a", "https://cas-bridge.xethub.hf.co/a"] {
            XCTAssertTrue(policy.permits(URL(string: allowed)), allowed)
        }
        for refused in ["http://huggingface.co/a", "https://huggingface.co.example.com/a", "https://evilhf.co/a", "https://example.com/a", "file:///tmp/a.bin"] {
            XCTAssertFalse(policy.permits(URL(string: refused)), refused)
        }
        XCTAssertTrue(ModelDownloadHostPolicy.anyHTTPS.permits(URL(string: "https://models.invalid/a")))
        XCTAssertFalse(ModelDownloadHostPolicy.anyHTTPS.permits(URL(string: "http://huggingface.co/a")))

        StubHuggingFace.handler = { _ in .init(status: 200, headers: [:], body: Data([1])) }
        let elsewhere = ASRModelInfo(
            id: "custom:0000000000000000", displayName: "x", fileName: "x.bin",
            downloadURL: URL(string: "https://example.com/x.bin")!, sizeBytes: 1, sha256: sha,
            memoryRequiredMB: 1, license: "", sourceDescription: "huggingface"
        )
        do {
            try await URLSessionASRModelDownloadClient(session: session, hostPolicy: .huggingFace)
                .downloadModel(elsewhere, to: directory.appendingPathComponent("x.download"), progress: { _ in })
            XCTFail("another host")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .unsupportedURL)
        }
        XCTAssertTrue(StubHuggingFace.requests.isEmpty, "nothing was asked of that host")

        // A redirect is checked the same way.
        let guardian = URLSessionASRModelDownloadClient.RedirectGuard(policy: policy)
        let task = session.dataTask(with: URL(string: "https://huggingface.co/org/repo/resolve/main/x.bin")!)
        let redirect = HTTPURLResponse(url: task.originalRequest!.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        let toCDN = URLRequest(url: URL(string: "https://us.aws.cdn.hf.co/file")!)
        let toElsewhere = URLRequest(url: URL(string: "https://example.com/file")!)
        let followed = await guardian.urlSession(session, task: task, willPerformHTTPRedirection: redirect, newRequest: toCDN)
        let refused = await guardian.urlSession(session, task: task, willPerformHTTPRedirection: redirect, newRequest: toElsewhere)
        XCTAssertEqual(followed?.url, toCDN.url)
        XCTAssertNil(refused)
    }

    func testTheSettingsPageAddsFromALinkThroughTheSharedDownload() throws {
        let page = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsRecognitionPane.swift"))
        XCTAssertTrue(page.contains("Label(localizer.t(L.Models.addLink), systemImage: \"link\")"), "the add menu offers a link")
        XCTAssertTrue(page.contains("L.Models.linkConfirm"), "nothing downloads before the size is confirmed")
        XCTAssertTrue(page.contains("addedFromLink: metadata"))
        let subtitles = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsSubtitlesPane.swift"))
        XCTAssertTrue(subtitles.contains("if let metadata = localRecognitionDownload.request?.addedFromLink"), "Retry downloads the same link again")
    }

    // MARK: - Fixtures

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func client() -> HuggingFaceModelMetadataClient {
        HuggingFaceModelMetadataClient(session: session, userAgent: "Moongate/0.9.5")
    }

    private func modelFile(payloadBytes: Int) -> Data {
        var data = Data()
        func append(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(0x6767_6d6c)
        for value: Int32 in [51_866, 1_500, 1_280, 20, 32, 448, 1_280, 20, 4, 128, 8] {
            append(UInt32(bitPattern: value))
        }
        data.append(Data((0..<payloadBytes).map { UInt8(truncatingIfNeeded: $0 &* 7) }))
        return data
    }

    private func sha256(_ data: Data) throws -> String {
        let url = directory.appendingPathComponent("hash-\(UUID().uuidString)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try ASRModelStore.sha256(of: url)
    }
}

/// Answers the test session's requests from `handler` and records them.
private final class StubHuggingFace: URLProtocol, @unchecked Sendable {
    struct Answer {
        var status: Int
        var headers: [String: String]
        var body: Data = Data()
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
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !answer.body.isEmpty { client?.urlProtocol(self, didLoad: answer.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
