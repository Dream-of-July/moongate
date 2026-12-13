import Foundation
import XCTest
@testable import MoongateCore

/// Choosing and translating the on-screen texts. Every model call goes through a fake
/// sender or a `URLProtocol` stub: nothing leaves this Mac.
final class ScreenTextSelectorTests: XCTestCase {
    // MARK: Reply

    func testReplyLinesBecomeVerdictsAndJunkIsIgnored() {
        let reply = """
        好的，以下是结果：
        t1|3|出口
        t2|0|
        t3| 2 |  小心 地滑
        not a line
        t9|3|没问过的编号
        t1|1|第二次回答
        t4|high|看不懂的重要度
        """
        let verdicts = ScreenTextSelector.parseReply(reply, asked: ["t1", "t2", "t3", "t4", "t5"])

        XCTAssertEqual(verdicts["t1"], .init(importance: 3, translation: "出口"), "The first answer for an id counts")
        XCTAssertEqual(verdicts["t2"], .init(importance: 0, translation: ""))
        XCTAssertEqual(verdicts["t3"], .init(importance: 2, translation: "小心 地滑"))
        XCTAssertNil(verdicts["t9"], "An id that was not asked about is dropped")
        XCTAssertNil(verdicts["t4"], "A line without a number for the importance is not an answer")
        XCTAssertNil(verdicts["t5"], "An id the model skipped has no verdict")
    }

    func testImportanceIsClampedAndNeedsATranslation() {
        let verdicts = ScreenTextSelector.parseReply("a|9|标题\nb|2|\nc|-4|装饰\nd|0|不该有的译文", asked: ["a", "b", "c", "d"])

        XCTAssertEqual(verdicts["a"]?.importance, 3)
        XCTAssertEqual(verdicts["b"], .init(importance: 0, translation: ""), "Nothing to show without a translation")
        XCTAssertEqual(verdicts["c"], .init(importance: 0, translation: ""))
        XCTAssertEqual(verdicts["d"], .init(importance: 0, translation: ""), "Importance 0 never carries a translation")
    }

    func testTranslationsAreFlattenedAndCapped() {
        let hostile = "第一行\u{0007}\u{001B}[31m\t第二行\u{202E}\u{0000}"
        XCTAssertEqual(ScreenTextSelector.sanitisedTranslation(hostile), "第一行[31m 第二行")

        let long = String(repeating: "字", count: 500)
        XCTAssertEqual(ScreenTextSelector.sanitisedTranslation(long).count, ScreenTextSelector.maximumTranslationLength)

        // A translation keeps "|" and ASS-looking braces as plain text: they are escaped where they are drawn.
        let verdicts = ScreenTextSelector.parseReply(#"t1|2|A|B {\pos(0,0)}"#, asked: ["t1"])
        XCTAssertEqual(verdicts["t1"]?.translation, #"A|B {\pos(0,0)}"#)
        let line = ScreenTextASS.dialogueLines(
            for: [ScreenTextLabel(
                itemID: "t1", start: 0, end: 1, side: .right, lines: [verdicts["t1"]?.translation ?? ""],
                fontSize: 12, anchorX: 0.5, anchorY: 0.5, alignment: 4,
                frame: ScreenTextBox(x: 0.5, y: 0.5, width: 0.1, height: 0.1)
            )],
            layout: SubtitleLayout(aspect: 16.0 / 9.0)
        ).joined()
        XCTAssertFalse(line.contains(#"{\pos(0,0)}"#), "A model cannot smuggle an override tag into the ASS line")
    }

    // MARK: Prompt

    func testCandidatesAreDescribedWithSizePlaceDurationAndNearbySpeech() {
        let candidates = [
            candidate("t1", "EXIT | 出口\nsecond line", box: ScreenTextBox(x: 0.05, y: 0.05, width: 0.2, height: 0.1), start: 10, end: 14),
            candidate("t2", "tiny", box: ScreenTextBox(x: 0.8, y: 0.9, width: 0.1, height: 0.03), start: 100, end: 102),
        ]
        let speech = [
            ScreenTextFilter.SpeechCue(start: 5, end: 6.5, text: "too early"),
            ScreenTextFilter.SpeechCue(start: 8, end: 9, text: "just before"),
            ScreenTextFilter.SpeechCue(start: 16, end: 18, text: "just after"),
            ScreenTextFilter.SpeechCue(start: 18, end: 19, text: "too late"),
        ]
        let prompt = ScreenTextSelector.userPrompt(batch: candidates, speech: speech, withImages: false)
        let lines = prompt.split(separator: "\n").map(String.init)

        XCTAssertEqual(lines.first, "t1|EXIT / 出口 second line|大字|左上|4.0秒", "A | or line break in the text cannot shift the fields")
        XCTAssertTrue(prompt.contains("just before"))
        XCTAssertTrue(prompt.contains("just after"))
        XCTAssertFalse(prompt.contains("too early"))
        XCTAssertFalse(prompt.contains("too late"))
        XCTAssertTrue(lines.contains("t2|tiny|小字|右下|2.0秒"))
        XCTAssertFalse(prompt.contains("图片"))
        XCTAssertTrue(ScreenTextSelector.userPrompt(batch: candidates, speech: [], withImages: true).contains("图片"))
    }

    func testTheSystemPromptSaysWhatToTranslateAndWhatToSkip() {
        let prompt = ScreenTextSelector.systemPrompt(
            targetLanguageDisplayName: "简体中文", sourceLanguageCode: "en", videoContext: "A walk\nthrough Tokyo"
        )
        for expected in ["编号|重要度|译文", "招牌", "聊天消息", "水印", "logo", "不要补充", "简体中文", "A walk through Tokyo"] {
            XCTAssertTrue(prompt.contains(expected), expected)
        }
    }

    func testTheShowsOwnNameAndSponsorsAreDecorative() {
        // A real check translated a talk show's own title card ("HUGE* CONVERSATIONS").
        let prompt = ScreenTextSelector.systemPrompt(targetLanguageDisplayName: "简体中文")
        let skip = prompt.components(separatedBy: "\n").first { $0.hasPrefix("2)") } ?? ""
        for expected in ["节目名", "频道名", "品牌名", "赞助商标志", "节目名标题卡"] {
            XCTAssertTrue(skip.contains(expected), expected)
        }
        // Title cards about the content still count.
        let translate = prompt.components(separatedBy: "\n").first { $0.hasPrefix("1)") } ?? ""
        XCTAssertTrue(translate.contains("讲内容的标题卡"))
    }

    // MARK: Selecting

    func testCandidatesGoOutInBatchesOfTwentyAndUnknownIdsAreDropped() async throws {
        let candidates = (1...45).map { candidate("t\($0)", "text \($0)") }
        let sender = ScreenTextFakeSender { parts in
            let asked = Self.ids(in: parts)
            return asked.map { "\($0)|2|译\($0)" }.joined(separator: "\n") + "\nzz|3|没问过"
        }
        let selector = ScreenTextSelector(settings: textOnlySettings(), sender: sender.send)

        let outcome = try await selector.select(candidates: candidates, speech: [], targetLanguage: "zh-Hans")

        XCTAssertEqual(sender.calls.map { Self.ids(in: $0).count }, [20, 20, 5])
        XCTAssertEqual(outcome.verdicts.count, 45)
        XCTAssertNil(outcome.verdicts["zz"])
        XCTAssertEqual(outcome.verdicts["t7"]?.translation, "译t7")
        XCTAssertEqual(outcome.imagesSent, 0)
        XCTAssertTrue(sender.calls.allSatisfy { call in !call.contains(where: \.isImage) })
    }

    func testAnIdTheModelSkippedHasNoVerdict() async throws {
        let sender = ScreenTextFakeSender { _ in "t1|3|出口" }
        let selector = ScreenTextSelector(settings: textOnlySettings(), sender: sender.send)

        let outcome = try await selector.select(
            candidates: [candidate("t1", "EXIT"), candidate("t2", "PUSH")], speech: [], targetLanguage: "zh-Hans"
        )

        XCTAssertEqual(Set(outcome.verdicts.keys), ["t1"])
    }

    func testOverTheLimitTheLongestShownAreAsked() async throws {
        let count = ScreenTextSelector.maximumCandidates + 10
        let candidates = (0..<count).map { candidate("t\($0)", "x", start: 0, end: Double($0 + 1)) }
        let sender = ScreenTextFakeSender { parts in Self.ids(in: parts).map { "\($0)|0|" }.joined(separator: "\n") }
        let selector = ScreenTextSelector(settings: textOnlySettings(), sender: sender.send)

        let outcome = try await selector.select(candidates: candidates, speech: [], targetLanguage: "zh-Hans")

        XCTAssertEqual(outcome.overLimit, Set((0..<10).map { "t\($0)" }), "The ten shortest are never sent")
        XCTAssertEqual(sender.calls.map { Self.ids(in: $0).count }.reduce(0, +), ScreenTextSelector.maximumCandidates)
    }

    // MARK: Screenshots

    func testScreenshotsGoWithEachCandidateOnceThePersonAgreed() async throws {
        let sender = ScreenTextFakeSender { _ in "t1|3|出口\nt2|0|" }
        let selector = ScreenTextSelector(
            settings: screenshotSettings(consent: true),
            sender: sender.send,
            crops: { candidate in candidate.id == "t1" ? Data([0xFF, 0xD8, 0x01]) : nil }
        )

        let outcome = try await selector.select(
            candidates: [candidate("t1", "EXIT"), candidate("t2", "PUSH")], speech: [], targetLanguage: "zh-Hans"
        )

        let parts = try XCTUnwrap(sender.calls.first)
        XCTAssertEqual(parts.filter(\.isImage), [.jpeg(Data([0xFF, 0xD8, 0x01]))], "One picture: t2 had none")
        XCTAssertTrue(parts.contains(.text(ScreenTextSelector.imageCaption(id: "t1"))))
        XCTAssertEqual(outcome.imagesSent, 1)
        XCTAssertFalse(outcome.imagesRejected)
    }

    func testWithoutConsentNoScreenshotLeavesThisMac() async throws {
        let sender = ScreenTextFakeSender { _ in "t1|3|出口" }
        let cropCalls = ScreenTextCounter()
        let selector = ScreenTextSelector(
            settings: screenshotSettings(consent: false),
            sender: sender.send,
            crops: { _ in
                cropCalls.increment()
                return Data([0xFF, 0xD8])
            }
        )

        _ = try await selector.select(candidates: [candidate("t1", "EXIT")], speech: [], targetLanguage: "zh-Hans")

        XCTAssertEqual(selector.judgement, .textOnly)
        XCTAssertEqual(cropCalls.value, 0, "Not even cut out")
        XCTAssertFalse(try XCTUnwrap(sender.calls.first).contains(where: \.isImage))
    }

    func testAServiceThatRefusesPicturesGetsTheBatchAgainAsTextAndTheRestAsText() async throws {
        let candidates = (1...25).map { candidate("t\($0)", "text \($0)") }
        let sender = ScreenTextFakeSender { parts in
            if parts.contains(where: \.isImage) {
                throw ModelImageInputRejected(statusCode: 400, underlying: .translateFailed("no images"))
            }
            return Self.ids(in: parts).map { "\($0)|1|译" }.joined(separator: "\n")
        }
        let selector = ScreenTextSelector(
            settings: screenshotSettings(consent: true), sender: sender.send, crops: { _ in Data([0xFF, 0xD8]) }
        )

        let outcome = try await selector.select(candidates: candidates, speech: [], targetLanguage: "zh-Hans")

        XCTAssertTrue(outcome.imagesRejected)
        XCTAssertEqual(outcome.imagesSent, 0)
        XCTAssertEqual(outcome.verdicts.count, 25)
        XCTAssertEqual(
            sender.calls.map { $0.contains(where: \.isImage) }, [true, false, false],
            "The refused batch once more as text, the next batch as text straight away"
        )
    }

    func testAnyOtherFailureIsNotRetriedAsText() async {
        let sender = ScreenTextFakeSender { _ in throw MoongateError.translateFailed("HTTP 401") }
        let selector = ScreenTextSelector(
            settings: screenshotSettings(consent: true), sender: sender.send, crops: { _ in Data([0xFF, 0xD8]) }
        )

        do {
            _ = try await selector.select(candidates: [candidate("t1", "EXIT")], speech: [], targetLanguage: "zh-Hans")
            XCTFail("Expected the failure to surface")
        } catch {
            XCTAssertEqual(sender.calls.count, 1)
        }
    }

    func testCancellationStopsBeforeTheNextBatch() async {
        let control = TaskControlToken()
        let sender = ScreenTextFakeSender { parts in
            control.cancel()
            return Self.ids(in: parts).map { "\($0)|1|译" }.joined(separator: "\n")
        }
        let selector = ScreenTextSelector(settings: textOnlySettings(), sender: sender.send)

        do {
            _ = try await selector.select(
                candidates: (1...30).map { candidate("t\($0)", "x") }, speech: [], targetLanguage: "zh-Hans",
                control: control
            )
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual(sender.calls.count, 1)
        }
    }

    // MARK: Requests

    func testOpenAIRequestCarriesTextAndImageURLParts() throws {
        let request = try makeOpenAIMultimodalRequest(
            settings: serviceSettings(.openAICompatible),
            system: "system words",
            parts: [.text("which matter?"), .jpeg(Data([1, 2, 3]))],
            maxTokens: 321
        )

        XCTAssertEqual(request.url?.absoluteString, "https://\(ScreenTextURLProtocol.host)/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "test-model")
        XCTAssertEqual(body["max_completion_tokens"] as? Int, 321)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["role"] as? String, "system")
        XCTAssertEqual(messages.first?["content"] as? String, "system words")
        let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["text", "image_url"])
        XCTAssertEqual(content[0]["text"] as? String, "which matter?")
        XCTAssertEqual(
            (content[1]["image_url"] as? [String: Any])?["url"] as? String,
            "data:image/jpeg;base64," + Data([1, 2, 3]).base64EncodedString()
        )
    }

    func testAnthropicRequestCarriesTextAndBase64ImageBlocks() throws {
        let request = try makeAnthropicMultimodalRequest(
            settings: serviceSettings(.anthropicCompatible),
            system: "system words",
            parts: [.text("which matter?"), .jpeg(Data([1, 2, 3]))],
            maxTokens: 321
        )

        XCTAssertEqual(request.url?.path, "/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "token")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["system"] as? String, "system words")
        XCTAssertEqual(body["max_tokens"] as? Int, 321)
        let content = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["text", "image"])
        let source = try XCTUnwrap(content[1]["source"] as? [String: Any])
        XCTAssertEqual(source["type"] as? String, "base64")
        XCTAssertEqual(source["media_type"] as? String, "image/jpeg")
        XCTAssertEqual(source["data"] as? String, Data([1, 2, 3]).base64EncodedString())
    }

    func testARequestNeedsAModelAndACredential() {
        var settings = serviceSettings(.openAICompatible)
        settings.translationAuthToken = ""
        XCTAssertThrowsError(try makeOpenAIMultimodalRequest(settings: settings, system: nil, parts: [.text("x")], maxTokens: 1))
        settings = serviceSettings(.anthropicCompatible)
        settings.translationModel = " "
        XCTAssertThrowsError(try makeAnthropicMultimodalRequest(settings: settings, system: nil, parts: [.text("x")], maxTokens: 1))
    }

    func testARefusedPictureRequestIsToldApartFromOtherFailures() async throws {
        URLProtocol.registerClass(ScreenTextURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(ScreenTextURLProtocol.self)
            ScreenTextURLProtocol.reset()
        }
        let noSleep: ModelRequestSleep = { _ in }
        let picture = [ModelMessagePart.text("x"), .jpeg(Data([1]))]

        for engine in [TranslationEngine.openAICompatible, .anthropicCompatible] {
            for status in [400, 404, 415, 422] {
                ScreenTextURLProtocol.reset(responses: [(status, #"{"error":{"message":"image input is not supported"}}"#)])
                do {
                    _ = try await sendMultimodalModelMessage(
                        settings: serviceSettings(engine), system: nil, parts: picture, maxTokens: 8, sleep: noSleep
                    )
                    XCTFail("Expected a rejection for \(status)")
                } catch let rejected as ModelImageInputRejected {
                    XCTAssertEqual(rejected.statusCode, status)
                }
            }

            // The same status on a request without a picture is an ordinary failure.
            ScreenTextURLProtocol.reset(responses: [(400, "{}")])
            do {
                _ = try await sendMultimodalModelMessage(
                    settings: serviceSettings(engine), system: nil, parts: [.text("x")], maxTokens: 8, sleep: noSleep
                )
                XCTFail("Expected a failure")
            } catch {
                XCTAssertTrue(error is MoongateError, "\(error)")
            }

            // A wrong key is not "this model cannot look at pictures".
            ScreenTextURLProtocol.reset(responses: [(401, "{}")])
            do {
                _ = try await sendMultimodalModelMessage(
                    settings: serviceSettings(engine), system: nil, parts: picture, maxTokens: 8, sleep: noSleep
                )
                XCTFail("Expected a failure")
            } catch {
                XCTAssertTrue(error is MoongateError, "\(error)")
            }
        }
    }

    func testRepliesOfBothProtocolsAreRead() async throws {
        URLProtocol.registerClass(ScreenTextURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(ScreenTextURLProtocol.self)
            ScreenTextURLProtocol.reset()
        }
        ScreenTextURLProtocol.reset(responses: [
            (429, "{}"),
            (200, #"{"choices":[{"message":{"content":"t1|3|出口"},"finish_reason":"stop"}]}"#),
        ])
        let openAI = try await sendMultimodalModelMessage(
            settings: serviceSettings(.openAICompatible), system: "s", parts: [.text("x"), .jpeg(Data([1]))],
            maxTokens: 8, sleep: { _ in }
        )
        XCTAssertEqual(openAI.text, "t1|3|出口", "429 is retried by the shared helper, like every model request")

        ScreenTextURLProtocol.reset(responses: [
            (200, #"{"content":[{"type":"text","text":"t1|3|出口"}],"stop_reason":"end_turn"}"#),
        ])
        let anthropic = try await sendMultimodalModelMessage(
            settings: serviceSettings(.anthropicCompatible), system: "s", parts: [.text("x")], maxTokens: 8, sleep: { _ in }
        )
        XCTAssertEqual(anthropic.text, "t1|3|出口")
    }

    // MARK: Fixtures

    private func candidate(
        _ id: String,
        _ text: String,
        box: ScreenTextBox = ScreenTextBox(x: 0.4, y: 0.4, width: 0.2, height: 0.06),
        start: Double = 0,
        end: Double = 3
    ) -> ScreenTextSelector.Candidate {
        ScreenTextSelector.Candidate(id: id, text: text, box: box, start: start, end: end)
    }

    private func serviceSettings(_ engine: TranslationEngine) -> AppSettings {
        AppSettings(
            translationEngine: engine,
            translationBaseURL: "https://\(ScreenTextURLProtocol.host)",
            translationModel: "test-model",
            translationAuthToken: "token"
        )
    }

    private func textOnlySettings() -> AppSettings {
        var settings = serviceSettings(.openAICompatible)
        settings.screenTextJudgement = .textOnly
        return settings
    }

    private func screenshotSettings(consent: Bool) -> AppSettings {
        var settings = serviceSettings(.openAICompatible)
        settings.screenTextJudgement = .textWithScreenshots
        settings.screenTextScreenshotConsentAccepted = consent
        return settings
    }

    /// The ids of the candidate lines in a request's first text part.
    static func ids(in parts: [ModelMessagePart]) -> [String] {
        guard case .text(let prompt)? = parts.first else { return [] }
        return prompt.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix(" "), line.contains("|") else { return nil }
            return line.split(separator: "|").first.map(String.init)
        }
    }
}

/// A model that answers from a closure and remembers what it was sent.
final class ScreenTextFakeSender: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [[ModelMessagePart]] = []
    private let reply: @Sendable ([ModelMessagePart]) throws -> String

    init(reply: @escaping @Sendable ([ModelMessagePart]) throws -> String) {
        self.reply = reply
    }

    var calls: [[ModelMessagePart]] { lock.withLock { received } }

    var send: MultimodalModelSender {
        { [self] _, _, parts, _ in
            lock.withLock { received.append(parts) }
            return ModelReply(text: try reply(parts), reachedOutputLimit: false)
        }
    }
}

final class ScreenTextCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class ScreenTextURLProtocol: URLProtocol, @unchecked Sendable {
    static let host = "screen-text.example.invalid"

    private static let lock = NSLock()
    private static var responses: [(Int, String)] = []

    static func reset(responses newResponses: [(Int, String)] = []) {
        lock.withLock { responses = newResponses }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // Past the script: an error that is neither retried nor read as "no pictures".
        let (status, body) = Self.lock.withLock { Self.responses.isEmpty ? (418, "{}") : Self.responses.removeFirst() }
        let response = HTTPURLResponse(
            url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
