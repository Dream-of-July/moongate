import Foundation
import MoongateMobileCore
import XCTest
@testable import MoongateCore

/// Term glosses (名词注释) on their own: which service can make them, what is
/// asked, what is believed of the answers, and what ends up in the file. Every
/// model call is a fake; the one real request goes to a `URLProtocol` stub.
final class GlossStageTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gloss-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Availability

    func testGlossesNeedDeepSeeksOwnEndpointOnTheOpenAICompatibleEngine() {
        XCTAssertEqual(GlossAvailability.of(GlossFixtures.settings()), .available)
        for base in ["https://api.deepseek.com/v1", "https://API.DeepSeek.com/", " https://api.deepseek.com "] {
            var settings = GlossFixtures.settings()
            settings.translationBaseURL = base
            XCTAssertTrue(GlossAvailability.of(settings).isAvailable, base)
        }
        let others = [
            "https://api.openai.com", "https://openrouter.ai/api", "http://api.deepseek.com",
            "https://api.deepseek.com.evil.example", "https://evil.example/api.deepseek.com",
            "https://user:pw@api.deepseek.com", "https://api.deepseek.com:8443", "api.deepseek.com", "",
        ]
        for base in others {
            var settings = GlossFixtures.settings()
            settings.translationBaseURL = base
            XCTAssertEqual(GlossAvailability.of(settings), .unavailable(.needsDeepSeekOfficial), base)
        }

        var anthropic = GlossFixtures.settings()
        anthropic.translationEngine = .anthropicCompatible
        XCTAssertFalse(GlossAvailability.of(anthropic).isAvailable, "Only the OpenAI-compatible engine")
        var apple = GlossFixtures.settings()
        apple.translationEngine = .appleTranslationLowLatency
        XCTAssertFalse(GlossAvailability.of(apple).isAvailable)
    }

    func testTheServiceTheTranslationReallyUsesDecides() {
        // Following the default service: that one counts, not the unused translation fields.
        var following = AppSettings()
        following.translationFollowsDefault = true
        following.aiEngine = .openAICompatible
        following.aiBaseURL = "https://api.deepseek.com"
        following.translationBaseURL = "https://llm.example.com"
        XCTAssertTrue(GlossAvailability.of(following).isAvailable)

        following.aiBaseURL = "https://llm.example.com"
        following.translationBaseURL = "https://api.deepseek.com"
        XCTAssertFalse(GlossAvailability.of(following).isAvailable)
    }

    func testTheReasonIsOneShortSentence() {
        let reason = GlossAvailability.unavailable(.needsDeepSeekOfficial).reasonText
        XCTAssertEqual(reason, CoreL10n.t(L.Glosses.unavailableReason))
        XCTAssertNil(GlossAvailability.available.reasonText)
        XCTAssertEqual(deepSeekWebSearchModel, "deepseek-flash")
    }

    // MARK: The search request

    func testTheSearchRequestNamesTheModelAndTheToolAndAsksForPlainText() throws {
        var settings = GlossFixtures.settings()
        settings.translationModel = "deepseek-chat"
        settings.translationAuthToken = "Bearer test-token"
        let request = try makeDeepSeekWebSearchRequest(settings: settings, system: "S", input: "U", maxTokens: 321)

        XCTAssertEqual(request.url?.absoluteString, "https://api.deepseek.com/chat/completions", "The documented path: under /v1 the search ran only sometimes")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "deepseek-flash", "Not the configured model: only this one searches")
        XCTAssertEqual(body["tools"] as? [[String: String]], [["type": "deepseek_web_search"]])
        XCTAssertNil(body["response_format"], "Anything but text is refused with these tools")
        XCTAssertNil(body["stream"])
        XCTAssertEqual(body["thinking"] as? [String: String], ["type": "disabled"])
        XCTAssertEqual(body["max_tokens"] as? Int, 321)
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages, [["role": "system", "content": "S"], ["role": "user", "content": "U"]])
    }

    func testTheSearchRequestNeedsACredential() {
        var settings = GlossFixtures.settings()
        settings.translationAuthToken = "  "
        XCTAssertThrowsError(try makeDeepSeekWebSearchRequest(settings: settings, system: nil, input: "U", maxTokens: 10))
    }

    func testCitationsAreReadFromTheAnnotationsInBothShapes() throws {
        let json = """
        {"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"山姆·奥特曼|OpenAI CEO\\n",
          "annotations":[
            {"type":"url_citation","url_citation":{"url":"https://example.org/a","title":"A","start_index":0,"end_index":17}},
            {"type":"url_citation","url":"https://example.org/b","start_index":3,"end_index":9},
            {"type":"url_citation","url_citation":{"url":"https://example.org/c","title":"C"}},
            {"type":"url_citation","url_citation":{"url":"https://example.org/d","start_index":9,"end_index":2}},
            {"type":"something_else","url":"https://example.org/e"},
            {"type":"url_citation","url_citation":{"title":"no address"}},
            "not an object"
          ]}}]}
        """
        let reply = try parseDeepSeekWebSearchReply(Data(json.utf8))
        XCTAssertEqual(reply.text, "山姆·奥特曼|OpenAI CEO\n", "Untrimmed: the positions count from its start")
        XCTAssertFalse(reply.reachedOutputLimit)
        XCTAssertEqual(reply.citations, [
            WebSearchCitation(url: "https://example.org/a", title: "A", range: 0..<17),
            WebSearchCitation(url: "https://example.org/b", title: nil, range: 3..<9),
            WebSearchCitation(url: "https://example.org/c", title: "C", range: nil),
            WebSearchCitation(url: "https://example.org/d", title: nil, range: nil),
        ])

        let bare = try parseDeepSeekWebSearchReply(Data(#"{"choices":[{"finish_reason":"length","message":{"content":"a|b"}}]}"#.utf8))
        XCTAssertEqual(bare.citations, [], "The key is left out when nothing was cited")
        XCTAssertTrue(bare.reachedOutputLimit)
        XCTAssertThrowsError(try parseDeepSeekWebSearchReply(Data(#"{"choices":[{"message":{"content":"  "}}]}"#.utf8)))
        XCTAssertThrowsError(try parseDeepSeekWebSearchReply(Data(#"{"error":{"message":"no"}}"#.utf8)))
    }

    func testTheRequestOnTheWireCarriesTheToolAndTheAnswerItsCitations() async throws {
        URLProtocol.registerClass(GlossSearchURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(GlossSearchURLProtocol.self)
            GlossSearchURLProtocol.reset()
        }
        GlossSearchURLProtocol.reset(responses: [(200, """
        {"choices":[{"finish_reason":"stop","message":{"content":"英伟达|美国芯片公司",
          "annotations":[{"type":"url_citation","url_citation":{"url":"https://example.org/nvidia","title":"N","start_index":0,"end_index":10}}]}}]}
        """)])
        // The stub's own host: no request of this test can reach a real service.
        var settings = GlossFixtures.settings()
        settings.translationBaseURL = "https://\(GlossSearchURLProtocol.host)"

        let reply = try await sendDeepSeekWebSearchMessage(
            settings: settings, system: "S", input: "英伟达|机构|他提到了英伟达的芯片", maxTokens: 500, sleep: { _ in }
        )

        XCTAssertEqual(reply.text, "英伟达|美国芯片公司")
        XCTAssertEqual(reply.citations, [WebSearchCitation(url: "https://example.org/nvidia", title: "N", range: 0..<10)])
        let sent = GlossSearchURLProtocol.received
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.url, "https://\(GlossSearchURLProtocol.host)/chat/completions")
        XCTAssertEqual(sent.first?.authorization, "Bearer test-token")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(sent.first?.body)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "deepseek-flash")
        XCTAssertEqual(body["tools"] as? [[String: String]], [["type": "deepseek_web_search"]])
        XCTAssertNil(body["response_format"])
    }

    func testAFailedSearchRequestIsAnErrorNotAnAnswer() async throws {
        URLProtocol.registerClass(GlossSearchURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(GlossSearchURLProtocol.self)
            GlossSearchURLProtocol.reset()
        }
        GlossSearchURLProtocol.reset(responses: [(400, #"{"error":{"message":"response_format is not supported"}}"#)])
        var settings = GlossFixtures.settings()
        settings.translationBaseURL = "https://\(GlossSearchURLProtocol.host)"
        do {
            _ = try await sendDeepSeekWebSearchMessage(settings: settings, system: nil, input: "x", maxTokens: 10, sleep: { _ in })
            XCTFail("expected an error")
        } catch let error as MoongateError {
            guard case .translateFailed(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("400"), message)
        }
    }

    // MARK: Picking

    func testATermCountsOnlyWhenItStandsInTheCueTheModelNamed() {
        let lines = GlossFixtures.lines()
        let reply = """
        1|山姆·奥特曼|人物
        2|英伟达|机构
        2|马斯克|人物
        4|山姆·奥特曼|人物
        9|英伟达|机构
        x|英伟达|机构
        3|AI|其他
        没有竖线的一行
        2|芯|其他
        2|（英伟达）|机构
        3|OpenAI
        """
        let picks = GlossPicker.parseReply(reply, chunk: lines)
        XCTAssertEqual(picks, [
            GlossPicker.Pick(number: 1, term: "山姆·奥特曼", kind: .person),
            GlossPicker.Pick(number: 2, term: "英伟达", kind: .organisation),
            GlossPicker.Pick(number: 3, term: "OpenAI", kind: .other),
        ], "Not in that cue, unknown cue, inside a longer word, one character, bracketed: all dropped")
    }

    func testATermIsOneCleanShortLine() {
        let text = "他提到了 Sam Altman 和 OpenAI 的 新计划"
        XCTAssertEqual(GlossPicker.validTerm("  Sam Altman ", in: text), "Sam Altman")
        XCTAssertNil(GlossPicker.validTerm("Sam\nAltman", in: text))
        XCTAssertNil(GlossPicker.validTerm("Sam\u{200B} Altman", in: "他提到了 Sam\u{200B} Altman"))
        XCTAssertNil(GlossPicker.validTerm("{\\an8}", in: "{\\an8} 你好"))
        XCTAssertNil(GlossPicker.validTerm("12", in: "一共 12 个"))
        XCTAssertNil(GlossPicker.validTerm(String(repeating: "长", count: 31), in: String(repeating: "长", count: 31)))
        XCTAssertNil(GlossPicker.validTerm("Open", in: text), "Inside OpenAI is not the word Open")
    }

    func testCandidatesAreAnchoredAtTheFirstCueAndCappedByHowOftenTheyAreSaid() {
        let lines = GlossFixtures.lines()
        // The model names the later cue; the gloss belongs where the term is first said.
        let late = GlossPicker.candidates(
            from: [.init(number: 3, term: "山姆·奥特曼", kind: .person), .init(number: 3, term: "山姆·奥特曼", kind: .other)],
            lines: lines
        )
        XCTAssertEqual(late, [GlossPicker.Candidate(term: "山姆·奥特曼", kind: .person, lineIndex: 0, occurrences: 2)])

        // 40 terms, each in one cue, and one said in three: the frequent one survives the cap.
        var many: [GlossPicker.Line] = (0..<40).map { index in
            GlossFixtures.line(index, start: Double(index) * 10, "这里说到术语\(GlossFixtures.letters(index))的事")
        }
        many += (40..<43).map { GlossFixtures.line($0, start: Double($0) * 10, "后来又提起Zeta计划") }
        var picks = (0..<40).map { GlossPicker.Pick(number: $0 + 1, term: "术语\(GlossFixtures.letters($0))", kind: .other) }
        picks.append(.init(number: 41, term: "Zeta计划", kind: .event))
        let capped = GlossPicker.candidates(from: picks, lines: many)
        XCTAssertEqual(capped.count, GlossPicker.maximumCandidates)
        XCTAssertEqual(capped.last?.term, "Zeta计划", "Kept for being said most, and listed in order of appearance")
        XCTAssertEqual(capped.first?.term, "术语\(GlossFixtures.letters(0))", "Earlier ones win among equals")
        XCTAssertEqual(capped.map(\.lineIndex), capped.map(\.lineIndex).sorted())
    }

    func testThePickerAsksInChunksWithoutAnyTool() async throws {
        let lines = (0..<(GlossPicker.chunkSize + 5)).map {
            GlossFixtures.line($0, start: Double($0) * 5, $0 == 0 ? "山姆·奥特曼来了" : "第\($0)句|带竖线")
        }
        let sender = GlossFakeTextSender { user in user.hasPrefix("1|") ? "1|山姆·奥特曼|人物" : GlossPicker.nothingToPick }
        let candidates = try await GlossPicker(settings: GlossFixtures.settings(), sender: sender.send)
            .pick(lines: lines, targetLanguage: "zh-Hans", videoContext: "标题")
        XCTAssertEqual(candidates.map(\.term), ["山姆·奥特曼"])
        XCTAssertEqual(sender.calls.count, 2, "150 cues, then the rest")
        XCTAssertTrue(sender.calls[0].user.contains("2|第1句/带竖线"), "A separator inside a cue would shift the fields")
        XCTAssertTrue(sender.calls[1].user.hasPrefix("151|"))
        XCTAssertTrue(try XCTUnwrap(sender.calls[0].system).contains("标题"))
    }

    func testAChunkWithNothingToPickIsAnAnswerTheRealSenderAccepts() async throws {
        // Through the sender the app uses, against a stub: a reply without any text is an
        // error there, so the prompt must ask for a line that says "nothing".
        URLProtocol.registerClass(GlossSearchURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(GlossSearchURLProtocol.self)
            GlossSearchURLProtocol.reset()
        }
        func answer(_ content: String) throws -> (Int, String) {
            let body: [String: Any] = ["choices": [["finish_reason": "stop", "message": ["content": content]]]]
            return (200, String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
        }
        let system = GlossPicker.systemPrompt(targetLanguageDisplayName: "简体中文")
        XCTAssertTrue(system.contains("只输出一行：\(GlossPicker.nothingToPick)"), system)
        XCTAssertFalse(system.contains("什么都不输出"), "An empty reply is an error to the sender")
        GlossSearchURLProtocol.reset(responses: [
            try answer("1|山姆·奥特曼|人物"),
            try answer(GlossPicker.nothingToPick),
        ])
        var settings = GlossFixtures.settings()
        settings.translationBaseURL = "https://\(GlossSearchURLProtocol.host)"
        let lines = (0..<(GlossPicker.chunkSize + 5)).map {
            GlossFixtures.line($0, start: Double($0) * 5, $0 == 0 ? "山姆·奥特曼来了" : "我们去公园散步")
        }
        let real: GlossTextSender = { settings, system, user, maxTokens in
            try await sendConfiguredMessage(settings: settings, system: system, userContent: user, maxTokens: maxTokens)
        }

        let candidates = try await GlossPicker(settings: settings, sender: real).pick(lines: lines, targetLanguage: "zh-Hans")

        XCTAssertEqual(candidates.map(\.term), ["山姆·奥特曼"], "What the first chunk gave is kept")
        XCTAssertEqual(GlossSearchURLProtocol.received.count, 2)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(GlossSearchURLProtocol.received.last?.body)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "deepseek-chat")
        XCTAssertNil(body["tools"])

        // And a video with nothing to gloss at all is a finished step, not a failure.
        GlossSearchURLProtocol.reset(responses: [try answer(GlossPicker.nothingToPick)])
        let none = try await GlossPicker(settings: settings, sender: real)
            .pick(lines: Array(lines.dropFirst().prefix(10)), targetLanguage: "zh-Hans")
        XCTAssertEqual(none, [])
    }

    func testALineCutOffAtTheOutputLimitIsNotRead() async throws {
        XCTAssertEqual(GlossPicker.completeLines(of: "a|b\nc|d", reachedOutputLimit: false), "a|b\nc|d")
        XCTAssertEqual(GlossPicker.completeLines(of: "a|b\nc|d", reachedOutputLimit: true), "a|b\n")
        XCTAssertEqual(GlossPicker.completeLines(of: "a|b\nc|d\n", reachedOutputLimit: true), "a|b\nc|d\n", "The last line was finished")
        XCTAssertEqual(GlossPicker.completeLines(of: "a|b", reachedOutputLimit: true), "")

        // Picking: "山姆" alone stands in the cue too, but it is half of the name.
        let lines = [GlossFixtures.line(0, start: 0, "英伟达和山姆 奥特曼来了")]
        let cut: GlossTextSender = { _, _, _, _ in ModelReply(text: "1|英伟达|机构\n1|山姆", reachedOutputLimit: true) }
        let picked = try await GlossPicker(settings: GlossFixtures.settings(), sender: cut).pick(lines: lines, targetLanguage: "zh-Hans")
        XCTAssertEqual(picked.map(\.term), ["英伟达"])

        // Looking up: "英伟达|美国" was going to be "美国芯片公司". Half a fact is another fact,
        // even when the service already put a source on it.
        let text = "山姆·奥特曼|OpenAI CEO\n英伟达|美国"
        let citations = [
            GlossFixtures.citation("https://example.org/altman", covering: "OpenAI CEO", in: text),
            GlossFixtures.citation("https://example.org/nvidia", covering: "英伟达|美国", in: text),
        ]
        let asked = GlossFixtures.queries(["山姆·奥特曼", "英伟达"])
        let whole = GlossVerifier.parseReply(
            WebSearchModelReply(text: text, citations: citations), asked: asked, targetLanguage: "zh-Hans"
        )
        XCTAssertEqual(whole.map(\.gloss), ["OpenAI CEO", "美国"])
        let truncated = GlossVerifier.parseReply(
            WebSearchModelReply(text: text, citations: citations, reachedOutputLimit: true), asked: asked, targetLanguage: "zh-Hans"
        )
        XCTAssertEqual(truncated, [
            GlossVerifier.Finding(term: "山姆·奥特曼", gloss: "OpenAI CEO", sources: ["https://example.org/altman"]),
        ])
    }

    func testThePromptAndTheParserAgreeOnTermAndExplanationOnly() {
        // Sources come from the service, never from what the model writes: the prompt asks
        // for no links, and a third field is not read.
        let prompt = GlossVerifier.systemPrompt(targetLanguage: "zh-Hans")
        XCTAssertTrue(prompt.contains("逐行 词|说明，"), prompt)
        XCTAssertFalse(prompt.contains("来源链接"), prompt)
        XCTAssertTrue(prompt.contains("先联网搜索"), prompt)
        let reply = WebSearchModelReply(
            text: "山姆·奥特曼|OpenAI CEO|https://example.org/altman\n英伟达|美国芯片公司|https://example.org/nvidia",
            citations: [
                WebSearchCitation(url: "https://example.org/altman", title: nil, range: nil),
                WebSearchCitation(url: "https://example.org/nvidia", title: nil, range: nil),
            ]
        )
        let findings = GlossVerifier.parseReply(reply, asked: GlossFixtures.queries(["山姆·奥特曼", "英伟达"]), targetLanguage: "zh-Hans")
        XCTAssertEqual(findings.map(\.gloss), ["OpenAI CEO", "美国芯片公司"], "The links never end up in the explanation")
        XCTAssertEqual(findings.map(\.sources), [[], []], "A citation with neither a position nor a title naming the term backs nothing")
    }

    // MARK: Believing the answers

    func testASourceBelongsToTheLineItsPositionFallsIn() {
        let text = "山姆·奥特曼|OpenAI CEO\n英伟达|美国芯片公司\n马斯克|"
        let reply = WebSearchModelReply(text: text, citations: [
            GlossFixtures.citation("https://example.org/altman", covering: "OpenAI CEO", in: text),
            GlossFixtures.citation("https://example.org/nvidia", covering: "美国芯片公司", in: text),
            GlossFixtures.citation("https://example.org/nvidia-2", covering: "英伟达|美国", in: text),
            GlossFixtures.citation("https://example.org/altman", covering: "山姆", in: text),
        ])
        let findings = GlossVerifier.parseReply(reply, asked: GlossFixtures.queries(["山姆·奥特曼", "英伟达", "马斯克"]), targetLanguage: "zh-Hans")
        XCTAssertEqual(findings, [
            GlossVerifier.Finding(term: "山姆·奥特曼", gloss: "OpenAI CEO", sources: ["https://example.org/altman"]),
            GlossVerifier.Finding(term: "英伟达", gloss: "美国芯片公司", sources: ["https://example.org/nvidia", "https://example.org/nvidia-2"]),
        ], "An empty explanation means the model was not sure: no gloss at all")
        XCTAssertTrue(findings.allSatisfy(\.isVerified))
    }

    func testALinkTheModelOnlyWritesDownProvesNothing() {
        // No positions: a citation counts for the line whose term its title names.
        let text = "山姆·奥特曼|OpenAI CEO|https://made-up.example/x\n英伟达|美国芯片公司|https://made-up.example/y"
        let reply = WebSearchModelReply(text: text, citations: [
            WebSearchCitation(url: "https://Example.org/altman/", title: "山姆‧奥特曼的新计划", range: nil),
        ])
        let findings = GlossVerifier.parseReply(reply, asked: GlossFixtures.queries(["山姆·奥特曼", "英伟达"]), targetLanguage: "zh-Hans")
        XCTAssertEqual(findings.map(\.sources), [["https://Example.org/altman/"], []], "Only what the service itself returned")
        XCTAssertEqual(findings.map(\.isVerified), [true, false])
    }

    func testOnlyPlainWebAddressesAreSources() {
        let text = "英伟达|美国芯片公司"
        let reply = WebSearchModelReply(text: text, citations: [
            "javascript:alert(1)", "file:///etc/passwd", "ftp://example.org/a", "https://", "//example.org/a",
            "https://user:pw@example.org/a", "https://example.org/a b", "https://example.org/\u{202E}a",
            "https://example.org/" + String(repeating: "a", count: 600),
        ].map { GlossFixtures.citation($0, covering: text, in: text) })
        let findings = GlossVerifier.parseReply(reply, asked: GlossFixtures.queries(["英伟达"]), targetLanguage: "zh-Hans")
        XCTAssertEqual(findings, [GlossVerifier.Finding(term: "英伟达", gloss: "美国芯片公司", sources: [])])
        XCTAssertEqual(GlossVerifier.validSourceURL(" HTTP://example.org/a?b=c "), "HTTP://example.org/a?b=c")
    }

    func testAtMostThreeSourcesAndEachOnce() {
        let text = "英伟达|美国芯片公司"
        let urls = ["https://a.example/1", "https://a.example/1", "https://a.example/2", "https://a.example/3", "https://a.example/4"]
        let reply = WebSearchModelReply(text: text, citations: urls.map { GlossFixtures.citation($0, covering: text, in: text) })
        let findings = GlossVerifier.parseReply(reply, asked: GlossFixtures.queries(["英伟达"]), targetLanguage: "zh-Hans")
        XCTAssertEqual(findings.first?.sources, ["https://a.example/1", "https://a.example/2", "https://a.example/3"])
    }

    func testAnExplanationIsOneShortHarmlessLine() {
        func gloss(_ raw: String, target: String = "zh-Hans") -> String? {
            GlossVerifier.sanitisedGloss(raw, term: "英伟达", targetLanguage: target)
        }
        XCTAssertEqual(gloss("  （美国芯片公司）。 "), "美国芯片公司")
        XCTAssertEqual(gloss("美国\n芯片\u{0007}公司"), "美国 芯片公司")
        XCTAssertEqual(gloss("{\\an8}美国\\N芯片公司"), "an8美国N芯片公司", "Nothing a subtitle renderer reads as a command")
        XCTAssertNil(gloss(""))
        XCTAssertNil(gloss("（）"))
        XCTAssertNil(gloss("英伟达"), "Repeating the term explains nothing")
        XCTAssertNil(gloss("见 https://example.org"))
        // 12 Chinese characters, counting other characters as half.
        XCTAssertEqual(gloss(String(repeating: "字", count: 12)), String(repeating: "字", count: 12))
        XCTAssertNil(gloss(String(repeating: "字", count: 13)), "Too long is dropped, never cut: half a fact is another fact")
        XCTAssertEqual(gloss("OpenAI首席执行官兼创始人"), "OpenAI首席执行官兼创始人", "3 + 9 = 12")
        XCTAssertNil(gloss("OpenAI首席执行官兼联合创始人"))
        XCTAssertNil(gloss("OpenAI chief executive officer"))
        // 30 characters for a translation without CJK characters.
        XCTAssertEqual(gloss("OpenAI chief executive officer", target: "en"), "OpenAI chief executive officer")
        XCTAssertNil(gloss("OpenAI's chief executive officer", target: "en"))
        XCTAssertTrue(GlossVerifier.usesCJKLimit("ja"))
        XCTAssertTrue(GlossVerifier.usesCJKLimit("ko"))
        XCTAssertFalse(GlossVerifier.usesCJKLimit("fr"))
    }

    func testOnlyTermsThatWereAskedAboutAreAnsweredAndOnlyOnce() {
        let text = "没问过|某人\n英伟达|美国芯片公司\n英伟达|另一种说法\n只有词"
        let findings = GlossVerifier.parseReply(
            WebSearchModelReply(text: text), asked: GlossFixtures.queries(["英伟达"]), targetLanguage: "zh-Hans"
        )
        XCTAssertEqual(findings.map(\.gloss), ["美国芯片公司"])
    }

    func testTermsAreLookedUpEightAtATimeWithTheirCue() async throws {
        let queries = (0..<19).map { GlossVerifier.Query(term: "术语\($0)", kind: .person, context: "第\($0)句|原话") }
        let sender = GlossFakeSearchSender { _ in WebSearchModelReply(text: "术语0|某人") }
        _ = try await GlossVerifier(settings: GlossFixtures.settings(), sender: sender.send)
            .verify(queries, targetLanguage: "zh-Hans")
        XCTAssertEqual(sender.calls.map { $0.user.split(separator: "\n").count }, [9, 9, 4], "The instruction to search, then the terms")
        XCTAssertTrue(sender.calls.allSatisfy { $0.user.hasPrefix(GlossVerifier.searchFirstInstruction + "\n") })
        XCTAssertTrue(sender.calls[0].user.hasPrefix(GlossVerifier.searchFirstInstruction + "\n术语0|人物|第0句/原话"))
        XCTAssertTrue(try XCTUnwrap(sender.calls[0].system).contains("12"))
        let english = GlossVerifier.systemPrompt(targetLanguage: "en")
        XCTAssertTrue(english.contains("30"), english)
    }

    // MARK: The stage

    func testTheStageWritesCheckedGlossesAnchoredWhereTheTermIsFirstSaid() async throws {
        let translated = try GlossFixtures.writeSubtitles(in: directory)
        let pick = GlossFakeTextSender { _ in "3|山姆·奥特曼|人物\n2|英伟达|机构\n2|马斯克|人物" }
        let search = GlossFakeSearchSender { _ in GlossFixtures.searchReply() }
        let stage = GlossStage(pickSender: pick.send, searchSender: search.send, now: { Date(timeIntervalSince1970: 2_000) })
        let events = GlossEventLog()

        let output = try await stage.run(
            GlossStage.Input(translatedSubtitle: translated, settings: GlossFixtures.settings(), title: "访谈"),
            control: nil,
            onEvent: { events.append($0) }
        )

        XCTAssertEqual(output.sidecar.lastPathComponent, "video.en.zh.screen.json")
        XCTAssertEqual(output.candidateCount, 2)
        XCTAssertEqual(output.shownCount, 2)
        XCTAssertFalse(output.foundNoSources)
        let document = try XCTUnwrap(ScreenTextDocument.load(from: output.sidecar))
        XCTAssertEqual(document.targetLanguage, "zh-Hans")
        XCTAssertEqual(document.items, [])
        XCTAssertEqual(document.glosses, [
            ScreenTextDocument.Gloss(
                id: "g1", term: "山姆·奥特曼", gloss: "OpenAI CEO", sources: ["https://example.org/altman"],
                cueKey: .init(index: 0, start: 0), verified: true
            ),
            ScreenTextDocument.Gloss(
                id: "g2", term: "英伟达", gloss: "美国芯片公司", sources: ["https://example.org/nvidia"],
                cueKey: .init(index: 1, start: 50), verified: true
            ),
        ])
        XCTAssertEqual(document.stages.glossed.completedAt, Date(timeIntervalSince1970: 2_000))
        XCTAssertFalse(document.stages.selected.isComplete, "Glosses say nothing about the on-screen text")
        XCTAssertEqual(GlossStage.completedSidecar(forTranslatedSubtitle: translated), output.sidecar)
        XCTAssertNil(ScreenTextStage.completedSidecar(forTranslatedSubtitle: translated))

        XCTAssertEqual(pick.calls.count, 1)
        XCTAssertEqual(search.calls.count, 1)
        XCTAssertEqual(
            search.calls.first?.user,
            "请先联网搜索，再回答。\n"
                + "山姆·奥特曼|人物|山姆·奥特曼今天宣布了新计划（原文：Sam Altman announced a new plan today）\n"
                + "英伟达|机构|他提到了英伟达的芯片（原文：He mentioned Nvidia's chips）"
        )
        XCTAssertEqual(events.values.first, .picking(1))
        XCTAssertEqual(events.values.last, .verifying(1))

        // What is shown: the term with its gloss, in the cue it is first said in.
        let cues = BurnOverlay.cues(of: try XCTUnwrap(GlossStage.subtitleDocument(forTranslatedSubtitle: translated)))
        let overlay = try XCTUnwrap(BurnOverlay.make(document: document, cues: cues, includeScreenText: true, includeGlosses: true))
        XCTAssertFalse(overlay.hasScreenText)
        let plan = overlay.resolved(layout: SubtitleLayout(aspect: 16.0 / 9.0)).glossPlan
        XCTAssertEqual(plan.text(for: .init(index: 0, start: 0)), "山姆·奥特曼（OpenAI CEO）今天宣布了新计划")
        XCTAssertEqual(plan.text(for: .init(index: 1, start: 50)), "他提到了英伟达（美国芯片公司）的芯片")
    }

    func testAGlossWithoutASourceIsKeptAsUncheckedAndNeverShown() async throws {
        let translated = try GlossFixtures.writeSubtitles(in: directory)
        let pick = GlossFakeTextSender { _ in "1|山姆·奥特曼|人物\n2|英伟达|机构" }
        // The service cited nothing; one line names a link of its own.
        let search = GlossFakeSearchSender { _ in
            WebSearchModelReply(text: "山姆·奥特曼|OpenAI CEO|https://made-up.example/a\n英伟达|美国芯片公司")
        }
        let output = try await GlossStage(pickSender: pick.send, searchSender: search.send).run(
            GlossStage.Input(translatedSubtitle: translated, settings: GlossFixtures.settings(), title: nil), control: nil
        )

        XCTAssertEqual(output.shownCount, 0)
        XCTAssertEqual(output.unverifiedCount, 2)
        XCTAssertTrue(output.foundNoSources)
        let document = try XCTUnwrap(ScreenTextDocument.load(from: output.sidecar))
        XCTAssertEqual(document.glosses.map(\.term), ["山姆·奥特曼", "英伟达"])
        XCTAssertEqual(document.glosses.map(\.verified), [false, false])
        XCTAssertEqual(document.glosses.map(\.sources), [[], []])
        XCTAssertTrue(document.stages.glossed.isComplete, "Done: asking again would cost again")
        let cues = BurnOverlay.cues(of: try XCTUnwrap(GlossStage.subtitleDocument(forTranslatedSubtitle: translated)))
        XCTAssertNil(BurnOverlay.make(document: document, cues: cues, includeScreenText: true, includeGlosses: true))
        XCTAssertNil(SubtitleExport.glossed(
            try XCTUnwrap(GlossStage.subtitleDocument(forTranslatedSubtitle: translated)), screenText: document
        ))
    }

    func testTheOnScreenTextAlreadyInTheFileStays() async throws {
        let translated = try GlossFixtures.writeSubtitles(in: directory)
        let sidecar = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: translated)
        let item = ScreenTextDocument.Item(
            id: "t1", start: 5, end: 10, box: ScreenTextBox(x: 0.1, y: 0.15, width: 0.3, height: 0.08),
            original: "EXIT ONLY", translation: "仅限出口", decision: .shown, reason: .important, importance: 3, placement: .right
        )
        var existing = ScreenTextDocument(targetLanguage: "zh-Hans", items: [item], glosses: [
            ScreenTextDocument.Gloss(id: "old", term: "旧词", gloss: "旧注释", cueKey: .init(index: 0, start: 0), verified: true),
        ])
        existing.stages.recognised = .init(completedAt: Date(timeIntervalSince1970: 1_000))
        existing.stages.selected = .init(completedAt: Date(timeIntervalSince1970: 1_000))
        // A field a later version wrote: it has to survive too.
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: existing.encodedData()) as? [String: Any])
        raw["laterVersionField"] = ["kept": true]
        try JSONSerialization.data(withJSONObject: raw).write(to: sidecar)

        let pick = GlossFakeTextSender { _ in "1|山姆·奥特曼|人物" }
        let search = GlossFakeSearchSender { _ in GlossFixtures.searchReply() }
        _ = try await GlossStage(pickSender: pick.send, searchSender: search.send).run(
            GlossStage.Input(translatedSubtitle: translated, settings: GlossFixtures.settings(), title: nil), control: nil
        )

        let document = try XCTUnwrap(ScreenTextDocument.load(from: sidecar))
        XCTAssertEqual(document.items, [item])
        XCTAssertEqual(document.stages.selected.completedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(document.stages.recognised.completedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(document.glosses.map(\.id), ["g1"], "Only the glosses are replaced")
        XCTAssertTrue(document.stages.glossed.isComplete)
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        XCTAssertEqual(written["laterVersionField"] as? [String: Bool], ["kept": true])
        XCTAssertNotNil(ScreenTextStage.completedSidecar(forTranslatedSubtitle: translated))
    }

    func testTheOnScreenTextStepLeavesTheGlossesAlone() async throws {
        let translated = try GlossFixtures.writeSubtitles(in: directory)
        _ = try await GlossStage(
            pickSender: GlossFakeTextSender { _ in "1|山姆·奥特曼|人物" }.send,
            searchSender: GlossFakeSearchSender { _ in GlossFixtures.searchReply() }.send
        ).run(GlossStage.Input(translatedSubtitle: translated, settings: GlossFixtures.settings(), title: nil), control: nil)

        let screen = ScreenTextStage(
            recognise: { _, _, _, _ in ScreenTextPipelineTests.recognition() },
            cachedRecognition: { _, _ in nil },
            sender: ScreenTextFakeSender { _ in "t1|3|仅限出口" }.send
        )
        let input = ScreenTextStage.Input(
            video: directory.appendingPathComponent("video.mp4"), translatedSubtitle: translated, sourceSubtitle: nil,
            settings: GlossFixtures.settings(), sourceLanguage: "en", title: nil
        )
        let output = try await screen.selectAndWrite(ScreenTextPipelineTests.recognition(), input: input, control: nil) { _ in }

        let document = try XCTUnwrap(ScreenTextDocument.load(from: output.sidecar))
        XCTAssertEqual(document.glosses.map(\.term), ["山姆·奥特曼"])
        XCTAssertTrue(document.stages.glossed.isComplete)
        XCTAssertTrue(document.stages.selected.isComplete)
        XCTAssertFalse(document.items.isEmpty)
    }

    func testAFileThisBuildCannotReadIsNotWrittenOver() async throws {
        let translated = try GlossFixtures.writeSubtitles(in: directory)
        let sidecar = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: translated)
        // Written by a later build: on-screen text this one cannot read.
        let newer = Data(#"{"schemaVersion":99,"items":[{"id":"t1","future":true}],"glosses":[]}"#.utf8)
        try newer.write(to: sidecar)
        XCTAssertNil(ScreenTextDocument.load(from: sidecar))
        let pick = GlossFakeTextSender { _ in "1|山姆·奥特曼|人物" }
        let search = GlossFakeSearchSender { _ in GlossFixtures.searchReply() }
        do {
            _ = try await GlossStage(pickSender: pick.send, searchSender: search.send).run(
                GlossStage.Input(translatedSubtitle: translated, settings: GlossFixtures.settings(), title: nil), control: nil
            )
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? GlossStage.Failure, .unreadableSidecar)
            XCTAssertEqual(error.localizedDescription, CoreL10n.t(L.Glosses.reasonUnreadableSidecar))
        }
        XCTAssertEqual(try Data(contentsOf: sidecar), newer)
        XCTAssertEqual(pick.calls.count + search.calls.count, 0, "Nothing is paid for that could not be kept")

        GlossStage.discardGlosses(forTranslatedSubtitle: translated)
        XCTAssertEqual(try Data(contentsOf: sidecar), newer)
    }

    func testDiscardingGlossesLeavesTheOnScreenTextAlone() throws {
        let translated = try GlossFixtures.writeSubtitles(in: directory)
        let sidecar = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: translated)
        GlossStage.discardGlosses(forTranslatedSubtitle: translated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path), "Nothing to forget, nothing written")

        var document = ScreenTextDocument(targetLanguage: "zh-Hans")
        document.stages.selected = .init(completedAt: Date(timeIntervalSince1970: 1_000))
        document.stages.glossed = .init(completedAt: Date(timeIntervalSince1970: 2_000))
        document.glosses = [ScreenTextDocument.Gloss(
            id: "g1", term: "山姆·奥特曼", gloss: "OpenAI CEO", sources: ["https://example.org/altman"],
            cueKey: .init(index: 0, start: 0), verified: true
        )]
        try document.write(to: sidecar)

        GlossStage.discardGlosses(forTranslatedSubtitle: translated)

        var expected = document
        expected.glosses = []
        expected.stages.glossed = .init()
        XCTAssertEqual(ScreenTextDocument.load(from: sidecar), expected)
        XCTAssertNil(GlossStage.completedSidecar(forTranslatedSubtitle: translated))
        XCTAssertNotNil(ScreenTextStage.completedSidecar(forTranslatedSubtitle: translated))
    }

    func testNothingToGlossIsAlsoDone() async throws {
        let translated = try GlossFixtures.writeSubtitles(in: directory)
        let search = GlossFakeSearchSender { _ in XCTFail("nothing to look up"); return WebSearchModelReply(text: "x") }
        let output = try await GlossStage(pickSender: GlossFakeTextSender { _ in GlossPicker.nothingToPick }.send, searchSender: search.send).run(
            GlossStage.Input(translatedSubtitle: translated, settings: GlossFixtures.settings(), title: nil), control: nil
        )
        XCTAssertEqual(output.candidateCount, 0)
        XCTAssertEqual(ScreenTextDocument.load(from: output.sidecar)?.glosses, [])
        XCTAssertNotNil(GlossStage.completedSidecar(forTranslatedSubtitle: translated))
        XCTAssertEqual(search.calls.count, 0)
    }

    func testAnotherServiceIsNeverAsked() async throws {
        let translated = try GlossFixtures.writeSubtitles(in: directory)
        let pick = GlossFakeTextSender { _ in "1|山姆·奥特曼|人物" }
        let search = GlossFakeSearchSender { _ in GlossFixtures.searchReply() }
        var settings = GlossFixtures.settings()
        settings.translationBaseURL = "https://llm.example.com"
        do {
            _ = try await GlossStage(pickSender: pick.send, searchSender: search.send).run(
                GlossStage.Input(translatedSubtitle: translated, settings: settings, title: nil), control: nil
            )
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? GlossStage.Failure, .unavailable(.needsDeepSeekOfficial))
            XCTAssertEqual(error.localizedDescription, CoreL10n.t(L.Glosses.unavailableReason))
        }
        XCTAssertEqual(pick.calls.count + search.calls.count, 0, "The credential of one service never goes to another")
        XCTAssertNil(GlossStage.completedSidecar(forTranslatedSubtitle: translated))
    }

    func testWithoutTheSubtitleDocumentThereIsNothingToAnchorIn() async throws {
        let translated = directory.appendingPathComponent("bare.en.zh.srt")
        try "1\n00:00:00,000 --> 00:00:04,000\n山姆·奥特曼来了\n".write(to: translated, atomically: true, encoding: .utf8)
        let pick = GlossFakeTextSender { _ in "1|山姆·奥特曼|人物" }
        do {
            _ = try await GlossStage(pickSender: pick.send, searchSender: GlossFakeSearchSender { _ in GlossFixtures.searchReply() }.send)
                .run(GlossStage.Input(translatedSubtitle: translated, settings: GlossFixtures.settings(), title: nil), control: nil)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? GlossStage.Failure, .noSubtitleDocument)
        }
        XCTAssertEqual(pick.calls.count, 0)
    }

    func testAVideoKeepsAtMostTwentyGlossesByTheRulesTheyAreShownWith() {
        // 26 checked glosses, one per cue, a minute apart; and one unchecked.
        let lines = (0..<27).map { GlossFixtures.line($0, start: Double($0) * 60, "这里说到术语\(GlossFixtures.letters($0))的事") }
        var glosses = (0..<26).map { index in
            ScreenTextDocument.Gloss(
                id: "g\(index + 1)", term: "术语\(GlossFixtures.letters(index))", gloss: "某个组织",
                sources: ["https://example.org/\(index)"], cueKey: lines[index].key, verified: true
            )
        }
        glosses.append(ScreenTextDocument.Gloss(
            id: "g27", term: "术语\(GlossFixtures.letters(26))", gloss: "没查到", cueKey: lines[26].key, verified: false
        ))
        let kept = GlossStage.keptGlosses(glosses, lines: lines, settings: GlossFixtures.settings())
        XCTAssertEqual(kept.filter(\.isInjectable).count, ScreenTextConstants.standard.maximumGlossesPerVideo)
        XCTAssertEqual(kept.filter(\.isInjectable).map(\.id), (1...20).map { "g\($0)" }, "Earlier ones win")
        XCTAssertEqual(kept.last?.id, "g27", "The unchecked one stays in the file, marked as such")

        // Two glosses 5 seconds apart: the rules show one, so one is kept.
        let close = [GlossFixtures.line(0, start: 0, "这里说到术语甲的事"), GlossFixtures.line(1, start: 5, "这里说到术语乙的事")]
        let pair = ["术语甲", "术语乙"].enumerated().map { index, term in
            ScreenTextDocument.Gloss(
                id: "g\(index + 1)", term: term, gloss: "某个组织", sources: ["https://example.org"],
                cueKey: close[index].key, verified: true
            )
        }
        XCTAssertEqual(GlossStage.keptGlosses(pair, lines: close, settings: GlossFixtures.settings()).map(\.id), ["g1"])
    }
}

// MARK: - Fixtures and fakes

enum GlossFixtures {
    /// DeepSeek's own endpoint on the OpenAI-compatible engine, with a made-up credential.
    static func settings() -> AppSettings {
        var settings = AppSettings(localASREnabled: true)
        settings.translationFollowsDefault = false
        settings.translationEngine = .openAICompatible
        settings.translationBaseURL = "https://api.deepseek.com"
        settings.translationModel = "deepseek-chat"
        settings.translationAuthToken = "test-token"
        settings.translationTargetLanguage = "zh-Hans"
        settings.smartTranslationPromptsEnabled = false
        return settings
    }

    static let cues: [SubtitleDocument.Cue] = [
        .init(start: 0, end: 4, original: "Sam Altman announced a new plan today", translation: "山姆·奥特曼今天宣布了新计划"),
        .init(start: 50, end: 54, original: "He mentioned Nvidia's chips", translation: "他提到了英伟达的芯片"),
        .init(start: 100, end: 104, original: "Sam Altman said it again at OpenAI", translation: "山姆·奥特曼在 OpenAI 又说了一遍"),
        .init(start: 150, end: 154, original: "We went for a walk", translation: "我们去公园散步"),
    ]

    static func line(_ index: Int, start: Double, _ translation: String, original: String = "") -> GlossPicker.Line {
        GlossPicker.Line(
            number: index + 1, key: .init(index: index, start: start), start: start, end: start + 4,
            translation: translation, original: original
        )
    }

    static func lines() -> [GlossPicker.Line] {
        cues.enumerated().map { line($0.offset, start: $0.element.start, $0.element.translation ?? "", original: $0.element.original) }
    }

    /// A distinct word per index, written with letters only (digits would make
    /// "术语1" a part of "术语10").
    static func letters(_ index: Int) -> String {
        let alphabet = Array("甲乙丙丁戊己庚辛壬癸")
        return String(alphabet[index / 10]) + String(alphabet[index % 10])
    }

    /// The translated subtitle and its cue-by-cue document, as the translator leaves them.
    static func writeSubtitles(in directory: URL, name: String = "video.en.zh.srt") throws -> URL {
        let translated = directory.appendingPathComponent(name)
        let srt = cues.enumerated().map { index, cue in
            "\(index + 1)\n\(secondsToSRTTime(cue.start)) --> \(secondsToSRTTime(cue.end))\n\(cue.translation ?? "")"
        }.joined(separator: "\n\n")
        try srt.write(to: translated, atomically: true, encoding: .utf8)
        try writeDocument(besideTranslatedSubtitle: translated)
        return translated
    }

    static func writeDocument(besideTranslatedSubtitle translated: URL) throws {
        let document = SubtitleDocument(targetLanguage: "zh-Hans", style: .translationOnly, cues: cues)
        try document.encodedData().write(to: SubtitleDocument.sidecarURL(forTranslatedSubtitle: translated))
    }

    static func queries(_ terms: [String]) -> [GlossVerifier.Query] {
        terms.map { GlossVerifier.Query(term: $0, kind: .other, context: "") }
    }

    /// A citation whose position is where `part` stands in `text`, in Unicode code points.
    static func citation(_ url: String, covering part: String, in text: String) -> WebSearchCitation {
        let range = text.range(of: part)!
        let start = text.unicodeScalars.distance(from: text.unicodeScalars.startIndex, to: range.lowerBound)
        let end = text.unicodeScalars.distance(from: text.unicodeScalars.startIndex, to: range.upperBound)
        return WebSearchCitation(url: url, title: nil, range: start..<end)
    }

    /// Both terms explained, each with a source of its own.
    static func searchReply() -> WebSearchModelReply {
        let text = "山姆·奥特曼|OpenAI CEO\n英伟达|美国芯片公司"
        return WebSearchModelReply(text: text, citations: [
            citation("https://example.org/altman", covering: "OpenAI CEO", in: text),
            citation("https://example.org/nvidia", covering: "美国芯片公司", in: text),
        ])
    }
}

/// The translation model of step one, made up.
final class GlossFakeTextSender: @unchecked Sendable {
    struct Call: Equatable {
        var system: String?
        var user: String
        var model: String
    }

    private let lock = NSLock()
    private var received: [Call] = []
    private let reply: @Sendable (String) throws -> String

    init(reply: @escaping @Sendable (String) throws -> String) {
        self.reply = reply
    }

    var calls: [Call] { lock.withLock { received } }

    var send: GlossTextSender {
        { [self] settings, system, user, _ in
            lock.withLock { received.append(Call(system: system, user: user, model: settings.translationModel)) }
            return ModelReply(text: try reply(user), reachedOutputLimit: false)
        }
    }
}

/// DeepSeek's web search of step two, made up.
final class GlossFakeSearchSender: @unchecked Sendable {
    struct Call: Equatable {
        var system: String?
        var user: String
        var baseURL: String
    }

    private let lock = NSLock()
    private var received: [Call] = []
    private let reply: @Sendable (String) throws -> WebSearchModelReply

    init(reply: @escaping @Sendable (String) throws -> WebSearchModelReply) {
        self.reply = reply
    }

    var calls: [Call] { lock.withLock { received } }

    var send: WebSearchModelSender {
        { [self] settings, system, user, _ in
            lock.withLock { received.append(Call(system: system, user: user, baseURL: settings.translationBaseURL)) }
            return try reply(user)
        }
    }
}

private final class GlossEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [GlossStage.Event] = []
    var values: [GlossStage.Event] { lock.withLock { events } }
    func append(_ event: GlossStage.Event) { lock.withLock { events.append(event) } }
}

/// Answers requests to its own made-up host and keeps what was sent.
private final class GlossSearchURLProtocol: URLProtocol, @unchecked Sendable {
    static let host = "gloss-search.example.invalid"

    struct Received {
        var url: String?
        var authorization: String?
        var body: Data?
    }

    private static let lock = NSLock()
    private static var responses: [(Int, String)] = []
    private static var requests: [Received] = []

    static var received: [Received] { lock.withLock { requests } }

    static func reset(responses newResponses: [(Int, String)] = []) {
        lock.withLock {
            responses = newResponses
            requests = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read)
        let (status, text) = Self.lock.withLock { () -> (Int, String) in
            Self.requests.append(Received(
                url: request.url?.absoluteString,
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                body: body
            ))
            // Past the script: an error that is not retried.
            return Self.responses.isEmpty ? (418, "{}") : Self.responses.removeFirst()
        }
        let response = HTTPURLResponse(
            url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
