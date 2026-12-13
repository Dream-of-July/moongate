import Foundation
import XCTest
@testable import MoongateCore

final class PageSnifferNetworkTests: XCTestCase {
    func testDeclaredOversizePageIsRejectedBeforeBodyAdmission() async throws {
        let state = StubState { _ in
            StubResponse(headers: ["Content-Type": "text/html", "Content-Length": "16777216"],
                         body: Data("<video src='/clip.mp4'></video>".utf8))
        }
        let session = makeSession(state)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await PageSniffer(session: session).sniff(pageURL: URL(string: "https://example.test/page")!)
            XCTFail("Declared oversized responses must be rejected before reading the body")
        } catch let error as MoongateError {
            guard case .sniffFailed = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testUnknownLengthPageStillEnforcesActualByteBudget() async throws {
        let state = StubState { _ in
            StubResponse(headers: ["Content-Type": "text/html"], body: Data(repeating: 32, count: 8 * 1024 * 1024 + 1))
        }
        let session = makeSession(state)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await PageSniffer(session: session).sniff(pageURL: URL(string: "https://example.test/page")!)
            XCTFail("Unknown-length bodies must not bypass the page budget")
        } catch let error as MoongateError {
            guard case .sniffFailed = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testRedirectRebuildsCookiesAndResolvesMediaAgainstFinalPage() async throws {
        let jar = FileManager.default.temporaryDirectory.appendingPathComponent("moongate-page-\(UUID().uuidString).txt")
        try "# Netscape HTTP Cookie File\norigin.example.test\tFALSE\t/private\tTRUE\t0\tsession\tfixture\n"
            .write(to: jar, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: jar) }
        let state = StubState { request in
            if request.url?.host == "origin.example.test" {
                return StubResponse(status: 302, headers: ["Location": "https://receiver.invalid/public/page"])
            }
            return StubResponse(headers: ["Content-Type": "text/html"], body: Data("<video src='clip.mp4'></video>".utf8))
        }
        let session = makeSession(state)
        defer { session.invalidateAndCancel() }

        let candidates = try await PageSniffer(cookieFileURL: jar, session: session)
            .sniff(pageURL: URL(string: "https://origin.example.test/private/start")!)

        XCTAssertEqual(candidates.map(\.url), ["https://receiver.invalid/public/clip.mp4"])
        let requests = state.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Cookie"), "session=fixture")
        XCTAssertNil(requests.last?.value(forHTTPHeaderField: "Cookie"))
    }

    func testRedirectLoopIsBounded() async {
        let state = StubState { _ in StubResponse(status: 302, headers: ["Location": "/again"]) }
        let session = makeSession(state)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await PageSniffer(session: session).sniff(pageURL: URL(string: "https://example.test/again")!)
            XCTFail("A redirect loop must fail")
        } catch { }

        XCTAssertTrue((2...20).contains(state.requests.count))
    }

    func testManyEmbedsBoundTitleConcurrencyAndPreserveOrder() async throws {
        let ids = (0..<24).map { String(format: "%011d", $0) }
        let html = ids.map { "<iframe src='https://www.youtube.com/embed/\($0)'></iframe>" }.joined(separator: "\n")
        let state = StubState { request in
            if request.url?.host == "www.youtube.com" {
                return StubResponse(headers: ["Content-Type": "application/json"],
                                    body: Data("{\"title\":\"Resolved title\"}".utf8), delay: 0.02, isTitle: true)
            }
            return StubResponse(headers: ["Content-Type": "text/html"], body: Data(html.utf8))
        }
        let session = makeSession(state)
        defer { session.invalidateAndCancel() }

        let candidates = try await PageSniffer(session: session).sniff(pageURL: URL(string: "https://example.test/page")!)

        XCTAssertTrue((1...4).contains(state.peakTitleRequests), "Observed \(state.peakTitleRequests) concurrent title requests")
        XCTAssertEqual(candidates.map(\.url), ids.map { "https://www.youtube.com/watch?v=\($0)" })
        XCTAssertTrue(candidates.allSatisfy { $0.title == "Resolved title" })
    }

    func testTitleDeadlineKeepsCandidatesWithoutWaitingForEverySlowEmbed() async throws {
        let ids = (0..<24).map { String(format: "%011d", $0) }
        let html = ids.map { "<iframe src='https://www.youtube.com/embed/\($0)'></iframe>" }.joined(separator: "\n")
        let state = StubState { request in
            if request.url?.host == "www.youtube.com" {
                return StubResponse(headers: ["Content-Type": "application/json"],
                                    body: Data("{\"title\":\"Slow title\"}".utf8), delay: 0.2, isTitle: true)
            }
            return StubResponse(headers: ["Content-Type": "text/html"], body: Data(html.utf8))
        }
        let session = makeSession(state)
        defer { session.invalidateAndCancel() }
        let start = ContinuousClock.now

        let candidates = try await PageSniffer(session: session, titleDeadline: .milliseconds(30))
            .sniff(pageURL: URL(string: "https://example.test/page")!)

        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        XCTAssertEqual(candidates.map(\.url), ids.map { "https://www.youtube.com/watch?v=\($0)" })
        XCTAssertFalse(candidates.contains { $0.title == "Slow title" })
        XCTAssertLessThanOrEqual(state.requests.filter { $0.url?.host == "www.youtube.com" }.count, 4)
    }

    private func makeSession(_ state: StubState) -> URLSession {
        StubProtocol.state = state
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }
}

private struct StubResponse {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var delay = 0.0
    var isTitle = false
}

private final class StubState: @unchecked Sendable {
    private let lock = NSLock()
    private let handler: (URLRequest) -> StubResponse
    private var recorded: [URLRequest] = []
    private var activeTitles = 0
    private var peakTitles = 0

    init(_ handler: @escaping (URLRequest) -> StubResponse) { self.handler = handler }
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    var peakTitleRequests: Int { lock.lock(); defer { lock.unlock() }; return peakTitles }
    func response(for request: URLRequest) -> StubResponse {
        let response = handler(request)
        lock.lock()
        recorded.append(request)
        if response.isTitle { activeTitles += 1; peakTitles = max(peakTitles, activeTitles) }
        lock.unlock()
        return response
    }
    func finished(_ response: StubResponse) {
        guard response.isTitle else { return }
        lock.lock(); activeTitles -= 1; lock.unlock()
    }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    static var state: StubState!
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let state = Self.state!
        let plan = state.response(for: request)
        let deliver = { [self] in
            lock.lock(); let shouldStop = stopped; lock.unlock()
            defer { state.finished(plan) }
            guard !shouldStop else { return }
            let response = HTTPURLResponse(url: request.url!, statusCode: plan.status, httpVersion: "HTTP/1.1", headerFields: plan.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !plan.body.isEmpty { client?.urlProtocol(self, didLoad: plan.body) }
            client?.urlProtocolDidFinishLoading(self)
        }
        if plan.delay > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + plan.delay, execute: deliver) }
        else { deliver() }
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock() }
}
