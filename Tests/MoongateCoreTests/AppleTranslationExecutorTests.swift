@testable import MoongateCore
import XCTest

final class AppleTranslationExecutorTests: XCTestCase {
    func testAppleTranslationPathUsesExecutorAndWritesBilingualSRT() async throws {
        let executor = RecordingAppleTranslationExecutor(rawResponses: [
            ("2", "晚安"),
            ("1", "你好世界")
        ])
        let settings = AppSettings(
            translationEngine: .appleTranslationLowLatency,
            translationBaseURL: "",
            translationModel: "",
            translationAuthToken: ""
        )
        let translator = ConfiguredTranslator(settings: settings, appleTranslationExecutor: executor)
        let source = try writeSRT("""
        1
        00:00:01,000 --> 00:00:02,000
        Hello world.

        2
        00:00:03,000 --> 00:00:04,000
        Good night.

        """)

        let output = try await translator.translate(
            srtFile: source,
            style: .bilingual,
            context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
            control: nil
        ) { _ in }

        let written = try String(contentsOf: output, encoding: .utf8)
        XCTAssertEqual(written, """
        1
        00:00:01,000 --> 00:00:02,000
        你好世界
        Hello world.

        2
        00:00:03,000 --> 00:00:04,000
        晚安
        Good night.

        """)

        // An invalid replacement must not overwrite the last complete SRT.
        let previousBytes = try Data(contentsOf: output)
        let invalidRetry = ConfiguredTranslator(
            settings: settings,
            appleTranslationExecutor: RecordingAppleTranslationExecutor(rawResponses: [
                ("2", "晚安"), ("01", "这不是原编号")
            ])
        )
        do {
            _ = try await invalidRetry.translate(
                srtFile: source, style: .bilingual,
                context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
                control: nil
            ) { _ in }
            XCTFail("Expected an altered identifier to fail before replacing the SRT.")
        } catch MoongateError.translateFailed {
            XCTAssertEqual(try Data(contentsOf: output), previousBytes)
        }

        let requests = await executor.recordedRequests()
        XCTAssertEqual(requests, [
            AppleTranslationBatchRequest(
                engine: .appleTranslationLowLatency,
                context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
                segments: [
                    AppleTranslationSegment(number: 1, text: "Hello world."),
                    AppleTranslationSegment(number: 2, text: "Good night.")
                ]
            )
        ])
    }

    func testNativeBatchRequiresEveryOriginalIdentifierExactlyOnce() throws {
        let segments = [
            AppleTranslationSegment(number: 7, text: "First."),
            AppleTranslationSegment(number: 14, text: "Second.")
        ]
        let ids = try AppleTranslationResponseIDs(segments: segments)
        XCTAssertEqual(try ids.translations(from: [("14", "  两句相同  "), ("7", "两句相同")]),
                       [7: "两句相同", 14: "两句相同"])
        let invalid: [[(String?, String)]] = [
            [("7", "一")],                                      // missing
            [("7", "一"), ("7", "二")],                        // duplicate replacing 14
            [("7", "一"), ("14", "二"), ("7", "同一编号")],    // all present plus duplicate
            [("7", "一"), ("14", "二"), ("23", "多余")],       // all present plus unknown
            [("7", "一"), (nil, "二")],
            [("7", "一"), ("014", "二")],
            [("7", "一"), ("+14", "二")],
            [("7", "一"), ("14", " \n\t ")]
        ]
        for reply in invalid {
            XCTAssertThrowsError(try ids.translations(from: reply)) {
                guard case MoongateError.translateFailed = $0 else {
                    return XCTFail("Unexpected error: \($0)")
                }
            }
        }
        XCTAssertThrowsError(try AppleTranslationResponseIDs(segments: [segments[0], segments[0]]))
    }

    func testAppleTranslationPathFailsWhenAnyResponseIsMissing() async throws {
        let executor = RecordingAppleTranslationExecutor(responses: [
            1: "第一句",
            3: "第三句"
        ])
        let translator = ConfiguredTranslator(
            settings: AppSettings(
                translationEngine: .appleTranslationLowLatency,
                translationBaseURL: "",
                translationModel: "",
                translationAuthToken: ""
            ),
            appleTranslationExecutor: executor
        )
        let source = try writeSRT("""
        1
        00:00:01,000 --> 00:00:02,000
        One.

        2
        00:00:03,000 --> 00:00:04,000
        Two.

        3
        00:00:05,000 --> 00:00:06,000
        Three.

        """)

        do {
            _ = try await translator.translate(
                srtFile: source,
                style: .chineseOnly,
                context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
                control: nil
            ) { _ in }
            XCTFail("Expected missing Apple Translation responses to fail.")
        } catch MoongateError.translateFailed(let message) {
            XCTAssertEqual(message, CoreL10n.text(
                en: "The model response format is invalid: missing translated lines",
                zhHans: "模型返回格式异常，缺失译文行",
                zhHant: "模型回傳格式異常，缺少譯文行"
            ))
        }
    }

    func testCloudEnginesDoNotUseAppleTranslationExecutor() async throws {
        let executor = RecordingAppleTranslationExecutor(responses: [
            1: "不应使用"
        ])
        let translator = ConfiguredTranslator(
            settings: AppSettings(
                translationEngine: .openAICompatible,
                translationBaseURL: "",
                translationModel: "",
                translationAuthToken: ""
            ),
            appleTranslationExecutor: executor
        )
        let source = try writeSRT("""
        1
        00:00:01,000 --> 00:00:02,000
        Hello.

        """)

        do {
            _ = try await translator.translate(
                srtFile: source,
                style: .bilingual,
                context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
                control: nil
            ) { _ in }
            XCTFail("Expected OpenAI-compatible path to keep using existing cloud validation.")
        } catch MoongateError.translateFailed(let message) {
            XCTAssertEqual(message, CoreL10n.text(
                en: "No model is configured. Enter a model name in Settings.",
                zhHans: "尚未配置模型，请在设置里填写模型名称。",
                zhHant: "尚未設定模型，請在設定裡填寫模型名稱。"
            ))
        }

        let requests = await executor.recordedRequests()
        XCTAssertEqual(requests, [])
    }

    func testDefaultAppleTranslationExecutorRequiresExplicitSourceLanguage() async throws {
        let executor = DefaultAppleTranslationExecutor()
        let request = AppleTranslationBatchRequest(
            engine: .appleTranslationLowLatency,
            context: TranslationContext(sourceLanguage: nil, targetLanguage: "zh-Hans"),
            segments: [AppleTranslationSegment(number: 1, text: "Hello.")]
        )

        do {
            _ = try await executor.translate(request)
            XCTFail("Expected missing source language to fail before runtime execution.")
        } catch MoongateError.translateFailed(let message) {
            XCTAssertEqual(message, CoreL10n.t(L.Core.appleTranslationNeedsSourceLanguage))
        }
    }

    func testPrecancelledControlTokenCancelsBeforeAppleExecutorRequest() async throws {
        let executor = RecordingAppleTranslationExecutor(responses: [
            1: "不应调用"
        ])
        let translator = ConfiguredTranslator(
            settings: AppSettings(
                translationEngine: .appleTranslationLowLatency,
                translationBaseURL: "",
                translationModel: "",
                translationAuthToken: ""
            ),
            appleTranslationExecutor: executor
        )
        let source = try writeSRT("""
        1
        00:00:01,000 --> 00:00:02,000
        Hello.

        """)
        let control = TaskControlToken()
        control.cancel()

        do {
            _ = try await translator.translate(
                srtFile: source,
                style: .bilingual,
                context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
                control: control
            ) { _ in }
            XCTFail("Expected a precancelled control token to cancel before invoking Apple Translation.")
        } catch MoongateError.cancelled {
            let requests = await executor.recordedRequests()
            XCTAssertEqual(requests, [])
        }
    }

    func testPausedControlTokenDelaysAppleExecutorRequestUntilResume() async throws {
        let executor = RecordingAppleTranslationExecutor(responses: [
            1: "你好"
        ])
        let translator = ConfiguredTranslator(
            settings: AppSettings(
                translationEngine: .appleTranslationLowLatency,
                translationBaseURL: "",
                translationModel: "",
                translationAuthToken: ""
            ),
            appleTranslationExecutor: executor
        )
        let source = try writeSRT("""
        1
        00:00:01,000 --> 00:00:02,000
        Hello.

        """)
        let control = TaskControlToken()
        control.pause()

        let task = Task<URL, Error> {
            try await translator.translate(
                srtFile: source,
                style: .chineseOnly,
                context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
                control: control
            ) { _ in }
        }
        defer {
            control.resume()
            task.cancel()
        }

        try await Task.sleep(nanoseconds: 30_000_000)
        let pausedRequests = await executor.recordedRequests()
        XCTAssertEqual(pausedRequests, [])

        control.resume()
        let output = try await value(of: task)
        let written = try String(contentsOf: output, encoding: .utf8)
        XCTAssertTrue(written.contains("你好"))
        let resumedRequests = await executor.recordedRequests()
        XCTAssertEqual(resumedRequests.count, 1)
    }

    private func writeSRT(_ text: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-apple-translation-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("sample.en.srt")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func value<T>(
        of task: Task<T, Error>,
        timeoutNanoseconds: UInt64 = 1_000_000_000
    ) async throws -> T {
        do {
            return try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask {
                    try await task.value
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    throw TestTimeoutError.timedOut
                }
                guard let value = try await group.next() else {
                    throw TestTimeoutError.timedOut
                }
                group.cancelAll()
                return value
            }
        } catch {
            task.cancel()
            throw error
        }
    }

    private enum TestTimeoutError: Error {
        case timedOut
    }
}

private actor RecordingAppleTranslationExecutor: AppleTranslationExecuting {
    private let result: @Sendable (AppleTranslationBatchRequest) throws -> [Int: String]
    private var requests: [AppleTranslationBatchRequest] = []

    init(responses: [Int: String]) {
        result = { _ in responses }
    }

    init(rawResponses: [(String?, String)]) {
        result = { request in
            try AppleTranslationResponseIDs(segments: request.segments).translations(from: rawResponses)
        }
    }

    func translate(_ request: AppleTranslationBatchRequest) async throws -> [Int: String] {
        requests.append(request)
        return try result(request)
    }

    func recordedRequests() -> [AppleTranslationBatchRequest] {
        requests
    }
}
