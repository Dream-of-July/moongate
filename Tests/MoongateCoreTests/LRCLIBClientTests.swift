import XCTest
@testable import MoongateCore

#if canImport(Darwin)
final class LRCLIBClientTests: XCTestCase {
    private var directory: URL!
    private var clock: LRCLIBTestClock!
    private var logs: LRCLIBTestLog!

    private let request = LyricsQuery.Request(trackName: "星空の歌", artistName: "Test Band")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-lrclib-\(UUID().uuidString)", isDirectory: true)
        clock = LRCLIBTestClock()
        logs = LRCLIBTestLog()
    }

    override func tearDownWithError() throws {
        LRCLIBStubProtocol.state = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func client(
        cache: Bool = true,
        configure: (inout LRCLIBClientConfiguration) -> Void = { _ in },
        _ handler: @escaping (URLRequest) -> LRCLIBStubResponse
    ) -> LRCLIBClient {
        LRCLIBStubProtocol.state = LRCLIBStubState(handler)
        var configuration = LRCLIBClientConfiguration(cacheDirectory: cache ? directory : nil)
        configure(&configuration)
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [LRCLIBStubProtocol.self]
        let clock = self.clock!
        let logs = self.logs!
        return LRCLIBClient(
            userAgent: LRCLIBClient.userAgent(version: "9.9.9"),
            configuration: configuration,
            session: URLSession(configuration: session),
            log: { logs.append($0) },
            sleep: { clock.sleep($0) },
            now: { clock.now }
        )
    }

    private var requests: [URLRequest] { LRCLIBStubProtocol.state?.requests ?? [] }

    private static func body(_ records: [LyricsCandidate]) -> Data {
        try! JSONEncoder().encode(records)
    }

    private static let records = [
        SyntheticLyrics.candidate(id: 1, track: "星空の歌", lines: SyntheticLyrics.skyLines, duration: 180),
    ]

    func testRequestNamesTheAppAndSendsNoAppIDOrCookies() async throws {
        let client = client { _ in LRCLIBStubResponse(body: Self.body(Self.records)) }
        let outcome = await client.search(request)
        XCTAssertEqual(outcome.records.map(\.id), [1])
        let sent = try XCTUnwrap(requests.first)
        XCTAssertEqual(
            sent.value(forHTTPHeaderField: "User-Agent"),
            "Moongate/9.9.9 (https://github.com/Dream-of-July/moongate)"
        )
        // An unregistered app id is rejected with 401, so none is sent.
        XCTAssertNil(sent.value(forHTTPHeaderField: "Lrclib-App-Id"))
        XCTAssertNil(sent.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(sent.url?.path, "/api/search")
    }

    func testSearchURLEncodesNamesSoPlusAndAmpersandSurvive() throws {
        let base = URL(string: "https://lrclib.net")!
        let structured = try XCTUnwrap(LRCLIBClient.searchURL(
            for: .init(trackName: "A+B & C", artistName: "星 空"), baseURL: base
        ))
        XCTAssertEqual(
            structured.absoluteString,
            "https://lrclib.net/api/search?track_name=A%2BB%20%26%20C&artist_name=%E6%98%9F%20%E7%A9%BA"
        )
        let free = try XCTUnwrap(LRCLIBClient.searchURL(for: .init(freeText: "silver river"), baseURL: base))
        XCTAssertEqual(free.query, "q=silver%20river")
        XCTAssertNil(LRCLIBClient.searchURL(for: .init(), baseURL: base))
    }

    func testRequestsWaitBetweenEachOther() async {
        let client = client(cache: false) { _ in LRCLIBStubResponse(body: Self.body(Self.records)) }
        _ = await client.search(request)
        XCTAssertTrue(clock.sleeps.isEmpty)
        _ = await client.search(.init(trackName: "星空の歌"))
        XCTAssertEqual(requests.count, 2)
        let spacing = clock.sleeps.first ?? 0
        XCTAssertGreaterThanOrEqual(spacing, 0.4)
        XCTAssertLessThanOrEqual(spacing, 0.5)
    }

    func testRateLimitRetriesOnceAfterRetryAfter() async {
        var calls = 0
        let client = client { _ in
            calls += 1
            return calls == 1
                ? LRCLIBStubResponse(status: 429, headers: ["Retry-After": "2"])
                : LRCLIBStubResponse(body: Self.body(Self.records))
        }
        let outcome = await client.search(request)
        XCTAssertEqual(outcome.records.map(\.id), [1])
        XCTAssertEqual(requests.count, 2)
        let wait = clock.sleeps.first ?? 0
        XCTAssertGreaterThanOrEqual(wait, 2)
        XCTAssertLessThanOrEqual(wait, 2.6)
    }

    func testSecondRateLimitGivesUp() async {
        let client = client { _ in LRCLIBStubResponse(status: 429, headers: ["Retry-After": "1"]) }
        let outcome = await client.search(request)
        XCTAssertEqual(outcome, .failed(.rateLimited))
        XCTAssertEqual(requests.count, 2)
    }

    func testRetryAfterOverTheLimitGivesUpWithoutWaiting() async {
        let client = client { _ in LRCLIBStubResponse(status: 429, headers: ["Retry-After": "30"]) }
        let outcome = await client.search(request)
        XCTAssertEqual(outcome, .failed(.rateLimited))
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(clock.sleeps.isEmpty)
    }

    func testServerErrorRetriesOnce() async {
        var calls = 0
        let recovering = client(cache: false) { _ in
            calls += 1
            return calls == 1 ? LRCLIBStubResponse(status: 503) : LRCLIBStubResponse(body: Self.body(Self.records))
        }
        let recovered = await recovering.search(request)
        XCTAssertEqual(recovered.records.count, 1)
        XCTAssertEqual(clock.sleeps.first, 1)

        let failing = client(cache: false) { _ in LRCLIBStubResponse(status: 500) }
        let failed = await failing.search(request)
        XCTAssertEqual(failed, .failed(.server))
        XCTAssertEqual(requests.count, 2)
    }

    func testTimeoutAndOtherStatusesGiveUp() async {
        let timingOut = client { _ in LRCLIBStubResponse(error: URLError(.timedOut)) }
        let timedOut = await timingOut.search(request)
        XCTAssertEqual(timedOut, .failed(.timeout))
        let missing = client { _ in LRCLIBStubResponse(status: 404) }
        let notFound = await missing.search(request)
        XCTAssertEqual(notFound, .failed(.badResponse))
        XCTAssertEqual(requests.count, 1)
    }

    func testOversizeResponsesAreRejected() async {
        let big = Data(repeating: UInt8(ascii: " "), count: 5000)
        let declared = client(configure: { $0.maximumResponseBytes = 1000 }) { _ in
            LRCLIBStubResponse(headers: ["Content-Length": "5000"], body: big)
        }
        let declaredOutcome = await declared.search(request)
        XCTAssertEqual(declaredOutcome, .failed(.tooLarge))
        let undeclared = client(configure: { $0.maximumResponseBytes = 1000 }) { _ in
            LRCLIBStubResponse(body: big)
        }
        let undeclaredOutcome = await undeclared.search(request)
        XCTAssertEqual(undeclaredOutcome, .failed(.tooLarge))
        XCTAssertEqual(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).count, 0)
    }

    func testInstrumentalAndEmptyRecordsAreDroppedAndAtMostTwentyKept() async {
        var many = (1...24).map { SyntheticLyrics.candidate(id: $0, track: "x\($0)", lines: SyntheticLyrics.skyLines) }
        many[0].instrumental = true
        many[1] = LyricsCandidate(id: 2, trackName: "empty", artistName: "x")
        let client = client { _ in LRCLIBStubResponse(body: Self.body(many)) }
        let ids = await client.search(request).records.map(\.id)
        XCTAssertEqual(ids, Array(3...20))
    }

    func testFreshCacheIsUsedWithoutTheNetwork() async {
        let client = client { _ in LRCLIBStubResponse(body: Self.body(Self.records)) }
        _ = await client.search(request)
        let second = await client.search(request)
        XCTAssertEqual(second, .records(Self.records.map { var r = $0; r.syncedLyrics = nil; return r }, fromCache: true))
        XCTAssertEqual(requests.count, 1)
    }

    func testCacheLifetimes() async {
        let client = client { _ in LRCLIBStubResponse(body: Self.body(Self.records)) }
        _ = await client.search(request)
        clock.advance(29 * 24 * 3600)
        _ = await client.search(request)
        XCTAssertEqual(requests.count, 1)
        clock.advance(2 * 24 * 3600)
        _ = await client.search(request)
        XCTAssertEqual(requests.count, 2, "a 30-day-old result is looked up again")

        // A result the scoring did not accept lives 3 days.
        await client.markUnaccepted(request)
        clock.advance(4 * 24 * 3600)
        _ = await client.search(request)
        XCTAssertEqual(requests.count, 3)
    }

    func testEmptyResultLivesThreeDays() async {
        let client = client { _ in LRCLIBStubResponse(body: Data("[]".utf8)) }
        _ = await client.search(request)
        clock.advance(2 * 24 * 3600)
        let cached = await client.search(request)
        XCTAssertEqual(cached, .records([], fromCache: true))
        clock.advance(2 * 24 * 3600)
        _ = await client.search(request)
        XCTAssertEqual(requests.count, 2)
    }

    func testWritingPrunesExpiredAndOldestFiles() async throws {
        let client = client(configure: { $0.maximumCacheFiles = 2 }) { _ in
            LRCLIBStubResponse(body: Self.body(Self.records))
        }
        _ = await client.search(.init(trackName: "one"))
        clock.advance(10)
        _ = await client.search(.init(trackName: "two"))
        clock.advance(10)
        _ = await client.search(.init(trackName: "three"))
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.count, 2)
        let oneKey = LRCLIBClient.cacheKey(for: LRCLIBClient.searchURL(for: .init(trackName: "one"), baseURL: URL(string: "https://lrclib.net")!)!)
        XCTAssertFalse(files.contains(oneKey + ".json"))

        // Expired files go at the next write.
        clock.advance(31 * 24 * 3600)
        _ = await client.search(.init(trackName: "four"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }

    func testCacheBytesAreCapped() async throws {
        let client = client(configure: { $0.maximumCacheBytes = 1 }) { _ in
            LRCLIBStubResponse(body: Self.body(Self.records))
        }
        _ = await client.search(.init(trackName: "one"))
        clock.advance(10)
        _ = await client.search(.init(trackName: "two"))
        // The newest file always stays, even over the cap.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }

    func testFailuresAreNotCached() async {
        var calls = 0
        let client = client { _ in
            calls += 1
            return calls == 1 ? LRCLIBStubResponse(error: URLError(.notConnectedToInternet)) : LRCLIBStubResponse(body: Self.body(Self.records))
        }
        let failed = await client.search(request)
        XCTAssertEqual(failed, .failed(.network))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let second = await client.search(request)
        XCTAssertEqual(second.records.count, 1)
        XCTAssertEqual(requests.count, 2)
    }

    func testLogsNeverNameTheSongOrTheQuery() async {
        var calls = 0
        let client = client { _ in
            calls += 1
            switch calls {
            case 1: return LRCLIBStubResponse(status: 429, headers: ["Retry-After": "1"])
            case 2: return LRCLIBStubResponse(body: Self.body(Self.records))
            default: return LRCLIBStubResponse(error: URLError(.timedOut))
            }
        }
        _ = await client.search(request)
        _ = await client.search(request)
        _ = await client.search(.init(trackName: "Lantern Song", artistName: "Silver Harbor"))
        let lines = logs.lines
        XCTAssertFalse(lines.isEmpty)
        for line in lines {
            for secret in ["星空", "Test Band", "Lantern", "Silver", "track_name", "lrclib.net", "%"] {
                XCTAssertFalse(line.contains(secret), "\(line) names \(secret)")
            }
        }
    }

    func testCancelledOrLateLookupsSendNothing() async {
        let client = client { _ in LRCLIBStubResponse(body: Self.body(Self.records)) }
        let control = TaskControlToken()
        control.cancel()
        let cancelled = await client.search(request, control: control)
        XCTAssertEqual(cancelled, .failed(.cancelled))
        let late = await client.search(request, deadline: clock.now.addingTimeInterval(-1))
        XCTAssertEqual(late, .failed(.outOfTime))
        XCTAssertTrue(requests.isEmpty)
    }

    func testRetryAfterParsing() {
        XCTAssertEqual(LRCLIBClient.retryAfterSeconds("3"), 3)
        XCTAssertNil(LRCLIBClient.retryAfterSeconds(nil))
        XCTAssertNil(LRCLIBClient.retryAfterSeconds("soon"))
        XCTAssertNotNil(LRCLIBClient.retryAfterSeconds("Wed, 21 Oct 2015 07:28:00 GMT"))
    }

    func testBuildVersionMatchesTheVersionFile() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let version = try String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(MoongateBuildInfo.version, version)
    }
}

final class LRCLIBTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    private var recorded: [TimeInterval] = []

    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    var sleeps: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return recorded }

    func sleep(_ seconds: TimeInterval) {
        lock.lock()
        recorded.append(seconds)
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock()
    }
}

final class LRCLIBTestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    func append(_ line: String) { lock.lock(); recorded.append(line); lock.unlock() }
}

struct LRCLIBStubResponse {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var error: URLError?
}

final class LRCLIBStubState: @unchecked Sendable {
    private let lock = NSLock()
    private let handler: (URLRequest) -> LRCLIBStubResponse
    private var recorded: [URLRequest] = []

    init(_ handler: @escaping (URLRequest) -> LRCLIBStubResponse) { self.handler = handler }
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    func response(for request: URLRequest) -> LRCLIBStubResponse {
        lock.lock()
        recorded.append(request)
        lock.unlock()
        return handler(request)
    }
}

final class LRCLIBStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var state: LRCLIBStubState?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let state = Self.state else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let plan = state.response(for: request)
        if let error = plan.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: plan.status, httpVersion: "HTTP/1.1", headerFields: plan.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !plan.body.isEmpty { client?.urlProtocol(self, didLoad: plan.body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
#endif
