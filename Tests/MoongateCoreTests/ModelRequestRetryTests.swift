@testable import MoongateCore
import XCTest

/// 模型请求的重试：429/5xx 按 2s、8s 退避最多两次，其余状态码立刻失败。
/// 传输用 URLProtocol 顶替，等待用注入的假 sleep，测试不联网也不真睡。
final class ModelRequestRetryTests: XCTestCase {
    private static let anthropicOK = #"{"content":[{"type":"text","text":"正常"}],"stop_reason":"end_turn"}"#
    private static let openAIOK = #"{"choices":[{"message":{"content":"正常"},"finish_reason":"stop"}]}"#
    private static let errorBody = #"{"error":{"message":"slow down"}}"#

    override func setUp() {
        super.setUp()
        ModelRetryURLProtocol.reset()
        URLProtocol.registerClass(ModelRetryURLProtocol.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(ModelRetryURLProtocol.self)
        ModelRetryURLProtocol.reset()
        super.tearDown()
    }

    private func settings(_ engine: TranslationEngine) -> AppSettings {
        AppSettings(
            translationEngine: engine,
            translationBaseURL: "https://\(ModelRetryURLProtocol.host)",
            translationModel: "test-model",
            translationAuthToken: "token"
        )
    }

    func testAnthropicRetriesTwiceThenSucceeds() async throws {
        ModelRetryURLProtocol.reset(responses: [
            (429, Self.errorBody),
            (503, Self.errorBody),
            (200, Self.anthropicOK)
        ])
        let sleeps = SleepRecorder()

        let reply = try await sendAnthropicMessage(
            settings: settings(.anthropicCompatible),
            system: nil,
            userContent: "hi",
            maxTokens: 16,
            sleep: sleeps.sleep
        )

        XCTAssertEqual(reply.text, "正常")
        XCTAssertFalse(reply.reachedOutputLimit)
        XCTAssertEqual(sleeps.recorded(), [2_000_000_000, 8_000_000_000])
        XCTAssertEqual(
            ModelRetryURLProtocol.capturedRequests().map { $0.url?.path },
            ["/v1/messages", "/v1/messages", "/v1/messages"]
        )
    }

    func testOpenAIChatCompletionRetriesTwiceThenSucceeds() async throws {
        ModelRetryURLProtocol.reset(responses: [
            (500, Self.errorBody),
            (429, Self.errorBody),
            (200, Self.openAIOK)
        ])
        let sleeps = SleepRecorder()

        let reply = try await sendOpenAIChatCompletion(
            settings: settings(.openAICompatible),
            instructions: nil,
            input: "hi",
            maxOutputTokens: 16,
            sleep: sleeps.sleep
        )

        XCTAssertEqual(reply.text, "正常")
        XCTAssertEqual(sleeps.recorded(), [2_000_000_000, 8_000_000_000])
        XCTAssertEqual(
            ModelRetryURLProtocol.capturedRequests().map { $0.url?.path },
            ["/v1/chat/completions", "/v1/chat/completions", "/v1/chat/completions"]
        )
    }

    func testGivesUpAfterTheLastDelay() async throws {
        for engine in [TranslationEngine.anthropicCompatible, .openAICompatible] {
            // 第四条 200 不应被用到：两次退避用完就该报错。
            ModelRetryURLProtocol.reset(responses: [
                (502, Self.errorBody),
                (502, Self.errorBody),
                (502, Self.errorBody),
                (200, engine == .anthropicCompatible ? Self.anthropicOK : Self.openAIOK)
            ])
            let sleeps = SleepRecorder()

            do {
                _ = try await sendConfigured(engine, sleep: sleeps.sleep)
                XCTFail("\(engine.rawValue) should give up after two retries")
            } catch MoongateError.translateFailed(let message) {
                XCTAssertTrue(message.contains("HTTP 502"), message)
                XCTAssertTrue(message.contains("slow down"), message)
            }

            XCTAssertEqual(sleeps.recorded(), [2_000_000_000, 8_000_000_000], engine.rawValue)
            XCTAssertEqual(ModelRetryURLProtocol.requestCount(), 3, engine.rawValue)
        }
    }

    func testNonRetryableStatusFailsAtOnce() async throws {
        for engine in [TranslationEngine.anthropicCompatible, .openAICompatible] {
            for status in [400, 401, 403, 404] {
                ModelRetryURLProtocol.reset(responses: [
                    (status, Self.errorBody),
                    (200, engine == .anthropicCompatible ? Self.anthropicOK : Self.openAIOK)
                ])
                let sleeps = SleepRecorder()

                do {
                    _ = try await sendConfigured(engine, sleep: sleeps.sleep)
                    XCTFail("\(engine.rawValue) HTTP \(status) should fail without retrying")
                } catch MoongateError.translateFailed(let message) {
                    XCTAssertTrue(message.contains("HTTP \(status)"), message)
                }

                XCTAssertEqual(sleeps.recorded(), [], "\(engine.rawValue) \(status)")
                XCTAssertEqual(ModelRetryURLProtocol.requestCount(), 1, "\(engine.rawValue) \(status)")
            }
        }
    }

    func testCancellationDuringBackoffIsReportedAsCancelled() async throws {
        ModelRetryURLProtocol.reset(responses: [
            (429, Self.errorBody),
            (200, Self.anthropicOK)
        ])

        do {
            _ = try await sendAnthropicMessage(
                settings: settings(.anthropicCompatible),
                system: nil,
                userContent: "hi",
                maxTokens: 16,
                sleep: { _ in throw CancellationError() }
            )
            XCTFail("A cancelled backoff should not go on to the next attempt")
        } catch MoongateError.cancelled {
            // expected
        }
        XCTAssertEqual(ModelRetryURLProtocol.requestCount(), 1)
    }

    func testMalformedSuccessBodyIsNotRetried() async throws {
        ModelRetryURLProtocol.reset(responses: [
            (200, #"{"unexpected":true}"#),
            (200, Self.openAIOK)
        ])
        let sleeps = SleepRecorder()

        do {
            _ = try await sendConfigured(.openAICompatible, sleep: sleeps.sleep)
            XCTFail("A 200 that is not a chat completion should fail")
        } catch MoongateError.translateFailed(let message) {
            XCTAssertTrue(message.contains("Chat Completions"), message)
        }
        XCTAssertEqual(sleeps.recorded(), [])
        XCTAssertEqual(ModelRetryURLProtocol.requestCount(), 1)
    }

    private func sendConfigured(
        _ engine: TranslationEngine,
        sleep: @escaping ModelRequestSleep
    ) async throws -> ModelReply {
        switch engine {
        case .anthropicCompatible:
            return try await sendAnthropicMessage(
                settings: settings(engine),
                system: nil,
                userContent: "hi",
                maxTokens: 16,
                sleep: sleep
            )
        case .openAICompatible:
            return try await sendOpenAIChatCompletion(
                settings: settings(engine),
                instructions: nil,
                input: "hi",
                maxOutputTokens: 16,
                sleep: sleep
            )
        case .appleTranslationLowLatency:
            throw MoongateError.translateFailed("not an HTTP engine")
        }
    }
}

private final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [UInt64] = []

    var sleep: ModelRequestSleep {
        { [self] nanoseconds in
            lock.lock()
            durations.append(nanoseconds)
            lock.unlock()
        }
    }

    func recorded() -> [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return durations
    }
}

private final class ModelRetryURLProtocol: URLProtocol, @unchecked Sendable {
    static let host = "model-retry.example.invalid"

    private static let lock = NSLock()
    private static var requests: [URLRequest] = []
    private static var responses: [(Int, String)] = []

    static func reset(responses newResponses: [(Int, String)] = []) {
        lock.lock()
        requests = []
        responses = newResponses
        lock.unlock()
    }

    static func requestCount() -> Int {
        capturedRequests().count
    }

    static func capturedRequests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    private static func recordAndNextResponse(_ request: URLRequest) -> (Int, String) {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        // 脚本用完还来请求：给一个不可重试的错误，让多出来的请求在断言里露出来。
        return responses.isEmpty ? (418, "{}") : responses.removeFirst()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let (statusCode, body) = Self.recordAndNextResponse(request)
        let response = HTTPURLResponse(
            url: request.url ?? URL(fileURLWithPath: "/"),
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
