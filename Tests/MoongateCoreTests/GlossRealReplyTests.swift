import Foundation
import MoongateMobileCore
import XCTest
@testable import MoongateCore

/// Term glosses against what DeepSeek's service really does, as seen in a real
/// check on 2026-12-13 (a 4-minute clip of an AI launch video, 79 cues): the
/// key of the default service, the documented path, sources in
/// `server_tool_calls` rather than `annotations`, searches that sometimes do not
/// run, and a picker that found too little. All offline: the reply is a trimmed
/// copy of the real one, and every request goes to a `URLProtocol` stub.
final class GlossRealReplyTests: XCTestCase {
    // MARK: Which key and which address

    /// The owner's setup: translation follows the default service, and only the
    /// default (AI) slot holds DeepSeek's key.
    private func followingDefault(base: String = "https://api.deepseek.com/v1") -> AppSettings {
        var settings = AppSettings(localASREnabled: true)
        settings.translationFollowsDefault = true
        settings.aiEngine = .openAICompatible
        settings.aiBaseURL = base
        settings.aiModel = "deepseek-chat"
        settings.aiAuthToken = "ai-slot-token"
        settings.translationEngine = .openAICompatible
        settings.translationBaseURL = "https://llm.example.com"
        settings.translationAuthToken = ""
        settings.translationTargetLanguage = "zh-Hans"
        return settings
    }

    func testTheSearchRequestUsesTheServiceTheTranslationReallyUses() throws {
        let settings = followingDefault()
        XCTAssertTrue(GlossAvailability.of(settings).isAvailable)
        let request = try makeDeepSeekWebSearchRequest(settings: settings, system: nil, input: "U", maxTokens: 10)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer ai-slot-token")
        XCTAssertEqual(request.url?.absoluteString, "https://api.deepseek.com/chat/completions",
                       "The documented path even when the base names /v1")

        // The same through the verifier, which hands the sender its own copy of the settings.
        let verifier = GlossVerifier(settings: settings, sender: { _, _, _, _ in WebSearchModelReply(text: "x|y") })
        let again = try makeDeepSeekWebSearchRequest(settings: verifier.settings, system: nil, input: "U", maxTokens: 10)
        XCTAssertEqual(again.value(forHTTPHeaderField: "Authorization"), "Bearer ai-slot-token")
        XCTAssertEqual(again.url, request.url)

        // Not following: the translation's own slot.
        var own = followingDefault()
        own.translationFollowsDefault = false
        own.translationBaseURL = "https://api.deepseek.com"
        own.translationAuthToken = "translation-slot-token"
        let separate = try makeDeepSeekWebSearchRequest(settings: own, system: nil, input: "U", maxTokens: 10)
        XCTAssertEqual(separate.value(forHTTPHeaderField: "Authorization"), "Bearer translation-slot-token")

        // A key only in the unused slot is no key.
        var empty = followingDefault()
        empty.aiAuthToken = " "
        empty.translationAuthToken = "translation-slot-token"
        XCTAssertThrowsError(try makeDeepSeekWebSearchRequest(settings: empty, system: nil, input: "U", maxTokens: 10))
    }

    func testOnTheWireTheDefaultServicesKeyGoesToTheDocumentedPath() async throws {
        URLProtocol.registerClass(RealReplyURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(RealReplyURLProtocol.self)
            RealReplyURLProtocol.reset()
        }
        RealReplyURLProtocol.reset(responses: [(200, Self.realReplyJSON)])
        let settings = followingDefault(base: "https://\(RealReplyURLProtocol.host)/v1/")

        let reply = try await sendDeepSeekWebSearchMessage(
            settings: settings, system: "S", input: "U", maxTokens: 400, sleep: { _ in }
        )

        XCTAssertEqual(RealReplyURLProtocol.received.map(\.url), ["https://\(RealReplyURLProtocol.host)/chat/completions"])
        XCTAssertEqual(RealReplyURLProtocol.received.map(\.authorization), ["Bearer ai-slot-token"])
        XCTAssertEqual(reply.sources.count, 6)
        XCTAssertEqual(reply.searchCount, 1)
    }

    // MARK: Reading the real reply

    func testSourcesAreReadFromTheServerToolCalls() throws {
        let reply = try parseDeepSeekWebSearchReply(Data(Self.realReplyJSON.utf8))
        XCTAssertEqual(reply.text, "Muse|Meta推出的个人AI智能体产品\nAlexandr Wang|Meta首席AI官，Scale AI创始人")
        XCTAssertEqual(reply.citations, [], "The real reply has no annotations")
        XCTAssertEqual(reply.searchCount, 1)
        XCTAssertEqual(reply.sources.map(\.url), [
            "http://app003.ftchinese.com/interactive/298568#1",
            "https://36kr.com/p/4023728414758534?f=rss#1",
            "https://inews.hket.com/article/4207520#1",
            "https://www.chinatimes.com/newspapers/20261025000175-260203?chdtv#1",
            "ftp://mirror.example.org/muse",
            "https://zhuanlan.zhihu.com/p/2092965382621550156",
        ], "A fetched page and a repeated address are not search results")
        XCTAssertEqual(reply.sources.first?.title, "Meta的AI神童汪滔")
        XCTAssertNotNil(reply.sources.first?.snippet)
        XCTAssertEqual(reply.sources.first?.queries, ["Meta 发布会 \"Muse\" 产品", "Scale AI 创始人 Alexandr Wang 简介"],
                       "Each page keeps the words it was searched for")

        // A reply that says nothing about its searches.
        let bare = try parseDeepSeekWebSearchReply(Data(#"{"choices":[{"message":{"content":"a|b"}}]}"#.utf8))
        XCTAssertNil(bare.searchCount)
        XCTAssertEqual(bare.sources, [])
    }

    func testEachTermKeepsOnlyThePagesThatNameIt() throws {
        var reply = try parseDeepSeekWebSearchReply(Data(Self.realReplyJSON.utf8))
        let asked = GlossFixtures.queries(["Muse", "Alexandr Wang"])

        // As it came, both explanations are over the width of 12 (13 and 14) and are dropped,
        // never cut: the prompt now asks for one identity only.
        XCTAssertEqual(GlossVerifier.parseReply(reply, asked: asked, targetLanguage: "zh-Hans"), [])

        reply.text = "Muse|Meta推出的AI智能体\nAlexandr Wang|Meta首席AI官"
        let findings = GlossVerifier.parseReply(reply, asked: asked, targetLanguage: "zh-Hans")
        XCTAssertEqual(findings, [
            GlossVerifier.Finding(term: "Muse", gloss: "Meta推出的AI智能体", sources: [
                "http://app003.ftchinese.com/interactive/298568#1",
                "https://inews.hket.com/article/4207520#1",
                "https://zhuanlan.zhihu.com/p/2092965382621550156",
            ]),
            // 汪滔's own profile does not name "Alexandr Wang"; "Alexander Wang" is close enough.
            GlossVerifier.Finding(term: "Alexandr Wang", gloss: "Meta首席AI官", sources: [
                "https://36kr.com/p/4023728414758534?f=rss#1",
                "https://inews.hket.com/article/4207520#1",
                "https://www.chinatimes.com/newspapers/20261025000175-260203?chdtv#1",
            ]),
        ], "Only pages naming the term, plain web addresses, at most three, in the order found")

        // A term no page names stays unverified.
        let other = GlossVerifier.parseReply(
            WebSearchModelReply(
                text: "Nat Friedman|投资人",
                sources: reply.sources.map { var page = $0; page.queries.append("Nat Friedman"); return page },
                searchCount: 1
            ),
            asked: GlossFixtures.queries(["Nat Friedman"]), targetLanguage: "zh-Hans"
        )
        XCTAssertEqual(other, [GlossVerifier.Finding(term: "Nat Friedman", gloss: "投资人", sources: [])])
        XCTAssertFalse(other[0].isVerified)
    }

    func testABatchThatRanNoSearchIsNotVerified() throws {
        // The stale answer seen when the service did not search.
        var reply = try parseDeepSeekWebSearchReply(Data(Self.realReplyJSON.utf8))
        reply.text = "Alexandr Wang|Scale AI创始人兼CEO"
        reply.searchCount = 0
        reply.citations = [WebSearchCitation(url: "https://example.org/a", title: nil, range: 0..<10)]
        let findings = GlossVerifier.parseReply(reply, asked: GlossFixtures.queries(["Alexandr Wang"]), targetLanguage: "zh-Hans")
        XCTAssertEqual(findings, [GlossVerifier.Finding(term: "Alexandr Wang", gloss: "Scale AI创始人兼CEO", sources: [])])

        reply.searchCount = nil
        XCTAssertFalse(
            GlossVerifier.parseReply(reply, asked: GlossFixtures.queries(["Alexandr Wang"]), targetLanguage: "zh-Hans")[0].sources.isEmpty,
            "Not reported is not the same as none"
        )
    }

    func testAPageBacksOnlyATermTheSearchThatFoundItAskedAbout() throws {
        // One search, for Muse only. Its pages also mention Alexandr Wang, whose
        // answer is the stale one from memory: it must not pass as checked.
        let json = Self.realReplyJSON.replacingOccurrences(
            of: #""queries":["Meta 发布会 \"Muse\" 产品","Scale AI 创始人 Alexandr Wang 简介"]"#,
            with: #""queries":["Meta Muse 模型"]"#
        )
        XCTAssertNotEqual(json, Self.realReplyJSON)
        var reply = try parseDeepSeekWebSearchReply(Data(json.utf8))
        XCTAssertEqual(reply.searchCount, 1)
        reply.text = "Muse|Meta推出的AI智能体\nAlexandr Wang|Scale AI创始人兼CEO"
        let findings = GlossVerifier.parseReply(
            reply, asked: GlossFixtures.queries(["Muse", "Alexandr Wang"]), targetLanguage: "zh-Hans"
        )
        XCTAssertEqual(findings.map(\.term), ["Muse", "Alexandr Wang"])
        XCTAssertEqual(findings[0].sources.count, 3)
        XCTAssertEqual(findings[1].sources, [], "Mentioned on a page found for another term")
        XCTAssertFalse(findings[1].isVerified)

        // A close spelling in the query counts as asking about the name.
        var close = reply
        close.sources = reply.sources.map { var page = $0; page.queries = ["Alexander Wang Meta"]; return page }
        XCTAssertFalse(GlossVerifier.parseReply(
            close, asked: GlossFixtures.queries(["Alexandr Wang"]), targetLanguage: "zh-Hans"
        )[0].sources.isEmpty)

        // Pages whose search words the service did not report back nothing.
        var unknown = reply
        unknown.sources = reply.sources.map { var page = $0; page.queries = []; return page }
        XCTAssertEqual(GlossVerifier.parseReply(
            unknown, asked: GlossFixtures.queries(["Muse"]), targetLanguage: "zh-Hans"
        )[0].sources, [])
    }

    func testAPageFoundByTwoSearchesKeepsTheWordsOfBoth() throws {
        let json = #"""
        {"choices":[{"message":{"content":"a|b","server_tool_calls":[{"calls":[
          {"kind":"search","action":{"queries":["Muse"]},"sources":[{"type":"url","url":"https://a.example/1","title":"Muse"}]},
          {"kind":"search","action":{"queries":["Alexandr Wang","Muse"]},"sources":[{"type":"url","url":"https://a.example/1","title":"x"}]}
        ]}]}}]}
        """#
        let reply = try parseDeepSeekWebSearchReply(Data(json.utf8))
        XCTAssertEqual(reply.sources, [
            WebSearchSource(url: "https://a.example/1", title: "Muse", queries: ["Muse", "Alexandr Wang"]),
        ])
    }

    // MARK: Matching a page to a term

    func testAPageNamesATermByWholeWordsFoldedForCaseAndWidth() {
        func supports(_ term: String, _ text: String) -> Bool { GlossSourceMatch.supports(term: term, text: text) }
        XCTAssertTrue(supports("Muse", "Meta推出的新款Muse AI智能体迅速走红"), "Chinese next to a Latin word is a boundary")
        XCTAssertTrue(supports("muse", "「 MUSE」誕生內幕"))
        XCTAssertTrue(supports("Muse", "全新ＡＩ代理Ｍｕｓｅ上线"), "Full-width letters")
        XCTAssertFalse(supports("Muse", "The Museum of Modern Art"))
        XCTAssertFalse(supports("Muse", "He mused about it"))
        XCTAssertFalse(supports("Meta", "Beta testers"))
        XCTAssertTrue(supports("汪滔", "Meta的AI神童汪滔"))
        XCTAssertTrue(supports("山姆·奥特曼", "山姆・奥特曼今天说"), "Middle dots of names are one")
        XCTAssertFalse(supports("汪滔", "汪涛的另一篇"))
        XCTAssertFalse(supports("", "anything"))
        XCTAssertFalse(supports("Muse", ""))
    }

    func testACloseSpellingOfANameCountsOnlyAboveTheThreshold() {
        func supports(_ term: String, _ text: String) -> Bool { GlossSourceMatch.supports(term: term, text: text) }
        XCTAssertTrue(supports("Alexandr Wang", "汪滔（Alexander Wang）也未完成麻省理工學院學業"))
        XCTAssertTrue(supports("Alexandr Wang", "Alexander Wang (알렉산더 왕) founded Scale AI"))
        XCTAssertFalse(supports("Alexandr Wang", "Alexis Wong"))
        XCTAssertFalse(supports("Alexandr Wang", "Alexander the Great"))
        XCTAssertFalse(supports("Alexandr Wang", "Wang Alexandr"), "Word order counts")
        XCTAssertTrue(supports("Sam Altman", "Sam Altmann said"), "One edit in 11 characters")
        XCTAssertFalse(supports("汪滔", "汪涛"), "No close spellings for Chinese characters")
        XCTAssertFalse(supports("Mark Chen", "Mark Chan joined"), "Each word on its own: one edit in four letters")
        XCTAssertTrue(supports("Alexandr Wang", "Alexander Wang"))
        XCTAssertFalse(supports("Alexandr Wong", "Alexander Wang"), "A close first name does not carry another word")
    }

    func testASiblingVersionNeverBacksAProductOrModel() {
        func supports(_ term: String, _ text: String) -> Bool { GlossSourceMatch.supports(term: term, text: text) }
        XCTAssertFalse(supports("Gemini 3", "Gemini 2.5 Pro 发布，性能大涨"))
        XCTAssertFalse(supports("Gemini 3", "谷歌 Gemini 2 上线"))
        XCTAssertFalse(supports("Gemini 3", "Gemini 3.5 Flash 发布"), "Not the whole-number part of another version")
        XCTAssertFalse(supports("iPhone 17", "iPhone 16 评测"))
        XCTAssertFalse(supports("Llama 4", "Meta 开源 Llama 3"))
        XCTAssertFalse(supports("GPT-5", "OpenAI 发布 GPT-4"))
        XCTAssertTrue(supports("Gemini 3", "谷歌发布 Gemini 3，推理更强"))
        XCTAssertTrue(supports("Gemini 3", "Gemini 3 Pro 上线"))
        XCTAssertTrue(supports("Gemini 2.5", "Gemini 2.5 Pro 发布"))
        XCTAssertTrue(supports("iPhone 17", "苹果 iPhone 17 发布会"))
        XCTAssertTrue(supports("Gemmini 3", "Gemini 3 上线"), "The letters may still be a close spelling")
        XCTAssertEqual(GlossSourceMatch.levenshtein(Array("alexandr wang"), Array("alexander wang")), 1)
        XCTAssertEqual(GlossSourceMatch.levenshtein(Array(""), Array("abc")), 3)
        XCTAssertEqual(GlossSourceMatch.levenshtein(Array("kitten"), Array("sitting")), 3)
    }

    // MARK: Picking on the real clip

    func testThePickingPromptNamesTheCategoriesAndRulesOutGenericWords() {
        let prompt = GlossPicker.systemPrompt(targetLanguageDisplayName: "简体中文")
        for word in ["人物", "公司或机构", "产品", "AI 模型", "事件", "地点", "作品", "梗"] {
            XCTAssertTrue(prompt.contains(word), word)
        }
        for generic in ["AI、", "智能体", "模型", "算法", "App"] {
            XCTAssertTrue(prompt.contains(generic), generic)
        }
        XCTAssertTrue(prompt.contains("最多挑 \(GlossPicker.maximumPicksPerChunk) 个"), prompt)
        XCTAssertTrue(prompt.contains("帮助从大到小"), prompt)
        XCTAssertTrue(prompt.contains("外文原名"), prompt)
        XCTAssertTrue(prompt.contains("只输出一行：\(GlossPicker.nothingToPick)"))
        XCTAssertEqual(GlossPicker.maximumPicksPerChunk, 15)
    }

    func testOnTheClipGenericWordsAreDroppedAndNamesKept() {
        let lines = Self.clipLines()
        // What a model following the prompt may answer for the clip.
        let reply = """
        3|Muse|产品
        2|ChatGPT|产品
        8|AI智能体|其他
        5|AI|其他
        67|智能体|其他
        6|谷歌搜索|产品
        65|Muse|产品
        40|Scale AI|机构
        14|AI领袖|人物
        """
        let picks = GlossPicker.parseReply(reply, chunk: lines)
        XCTAssertEqual(picks, [
            GlossPicker.Pick(number: 3, term: "Muse", kind: .product),
            GlossPicker.Pick(number: 2, term: "ChatGPT", kind: .product),
            GlossPicker.Pick(number: 6, term: "谷歌搜索", kind: .product),
            GlossPicker.Pick(number: 65, term: "Muse", kind: .product),
            GlossPicker.Pick(number: 14, term: "AI领袖", kind: .person),
        ], "Generic words never count; a term not in its cue is dropped")
        let candidates = GlossPicker.candidates(from: picks, lines: lines)
        XCTAssertEqual(candidates.map(\.term), ["ChatGPT", "Muse", "谷歌搜索", "AI领袖"])
        XCTAssertEqual(candidates.first { $0.term == "Muse" }?.occurrences, 8, "Muse is said in eight of these cues")

        XCTAssertTrue(GlossPicker.isGeneric("AI 智能体"))
        XCTAssertTrue(GlossPicker.isGeneric("ＡＩ"))
        XCTAssertFalse(GlossPicker.isGeneric("OpenAI"))
        XCTAssertFalse(GlossPicker.isGeneric("Muse AI"))
    }

    func testAtMostFifteenPicksAChunkInTheModelsOrder() {
        let lines = (0..<20).map { GlossFixtures.line($0, start: Double($0) * 10, "这里说到术语\(GlossFixtures.letters($0))的事") }
        let reply = (0..<20).reversed().map { "\($0 + 1)|术语\(GlossFixtures.letters($0))|其他" }.joined(separator: "\n")
        let picks = GlossPicker.parseReply(reply, chunk: lines)
        XCTAssertEqual(picks.count, 15)
        XCTAssertEqual(picks.first?.number, 20, "The first the model named is the most helpful")
        XCTAssertEqual(picks.last?.number, 6)
    }

    func testKindsIncludeProductsAndPlaces() {
        XCTAssertEqual(GlossPicker.Kind(reply: "产品"), .product)
        XCTAssertEqual(GlossPicker.Kind(reply: "AI模型"), .product)
        XCTAssertEqual(GlossPicker.Kind(reply: "地点"), .place)
        XCTAssertEqual(GlossPicker.Kind(reply: "公司"), .organisation)
        XCTAssertEqual(GlossPicker.Kind.product.label, "产品")
        XCTAssertEqual(GlossPicker.Kind.place.label, "地点")
    }

    // MARK: Fixtures

    /// Cues of the real clip (public video), as the translator left them.
    static func clipLines() -> [GlossPicker.Line] {
        let cues: [(Int, Double, String, String)] = [
            (1, 0.01, "现在正在发生的事非常重大", "What's happening right now is a big deal."),
            (2, 1.89, "这是自ChatGPT以来最大的一次发布", "This is the biggest launch since ChatGPT."),
            (3, 3.93, "它叫Muse。“Muse。”“Muse。”“让科技圈炸开了锅”", "It's called Muse. \"Muse.\" \"Muse.\" \"Has the tech world buzzing.\""),
            (4, 8.16, "“22天500万下载量。”“超越ChatGPT。”而且是他打造的", "million downloads in 22 days. \"Surpassing ChatGPT\" And he built it."),
            (5, 13.28, "大多数人用AI来回答问题，基本上就是", "Most people are using AI to answer questions, basically"),
            (6, 15.86, "升级版的谷歌搜索", "glorified Google search."),
            (7, 17.41, "这完全是另一回事", "This is something totally different."),
            (8, 18.81, "“这是一款AI智能体”“为日常生活而打造。”“我们相信Muse", "\"It's an AI agent\" \"Built for everyday life.\" \"We believe that Muse will"),
            (9, 23.38, "能帮你赚钱。”“有人让Muse帮忙规划", "make you money.\" \"One guy had Muse help plan a weekend away with his"),
            (14, 45.0, "失控——而与此同时，最重要的AI领袖们正警告", "get out of control, all at a time when the most important AI leaders are warning"),
            (17, 55.0, "如果你明白Muse现在正在发生什么，你就会明白", "If you understand what's happening right now with Muse, you'll understand"),
            (60, 170.0, "我觉得另一件有意思的事是，鉴于Muse有多受欢迎", "I think one other interesting thing is given how popular Muse"),
            (65, 186.057, "Muse是自ChatGPT以来增长最快的消费级工具", "Muse is the fastest-growing consumer tool since ChatGPT."),
            (67, 193.687, "我们可能正从聊天机器人转向智能体，但已经有很多其他热门智能体，", "we're moving maybe from chatbots to agents, but there have been a lot of"),
            (69, 203.427, "Muse现在会这样爆发？", "this is happening for Muse right now?"),
            (70, 205.157, "为什么Muse现在这么火？", "Why is Muse exploding like this?"),
        ]
        return cues.map { number, start, translation, original in
            GlossPicker.Line(
                number: number, key: .init(index: number - 1, start: start), start: start, end: start + 2,
                translation: translation, original: original
            )
        }
    }

    /// The real reply of 2026-12-13, trimmed: shorter snippets and addresses, one
    /// page fetch, one repeated address and one non-web address added.
    static let realReplyJSON = #"""
    {"id":"88d53f32","object":"chat.completion","model":"deepseek-flash","choices":[{"index":0,"message":{"role":"assistant",
      "content":"Muse|Meta推出的个人AI智能体产品\nAlexandr Wang|Meta首席AI官，Scale AI创始人",
      "server_tool_calls":[{"index":0,"calls":[
        {"index":0,"id":"srvtoolu_1","type":"deepseek_web_search","kind":"search",
         "action":{"type":"search","queries":["Meta 发布会 \"Muse\" 产品","Scale AI 创始人 Alexandr Wang 简介"]},"status":"completed",
         "sources":[
          {"type":"url","url":"http://app003.ftchinese.com/interactive/298568#1","title":"Meta的AI神童汪滔","snippet":"就在五周前，Meta推出的新款Muse AI智能体迅速走红，成为应用商店下载量最高的免费应用。","site_name":"FT中文网","site_icon":"https://cdn.deepseek.com/site-icons/ftchinese.com","published_at":"2026-10-16T16:00:00+00:00"},
          {"type":"url","url":"https://36kr.com/p/4023728414758534?f=rss#1","title":"年轻战时CEO：如何打赢Meta的AI逆转战役-36氪","snippet":"他叫Alexandr Wang，中文名汪滔，Scale AI的创始人，被挖进Meta，出任首席AI官。","site_name":"36氪","published_at":"2026-10-12T16:00:00+00:00"},
          {"type":"url","url":"https://inews.hket.com/article/4207520#1","title":"【META｜汪滔】Meta AI掌舵人Alexandr Wang剖白：拆解「 Muse」誕生內幕","snippet":"Meta首席AI官Alexandr Wang（汪滔）近日接受播客節目訪問。","site_name":"香港經濟日報HKET","published_at":"2026-10-11T16:00:00+00:00"},
          {"type":"url","url":"https://www.chinatimes.com/newspapers/20261025000175-260203?chdtv#1","title":"汪滔 引領臉書邁入AI時代 - 全球財經","snippet":"汪滔（Alexander Wang）也未完成麻省理工學院（MIT）學業，19歲就創辦資料標註公司Scale AI。","site_name":"中時新聞網","published_at":"2026-10-24T16:00:00+00:00"},
          {"type":"url","url":"https://36kr.com/p/4023728414758534?f=rss#1","title":"重复的地址 Muse","snippet":"Muse"},
          {"type":"url","url":"ftp://mirror.example.org/muse","title":"Muse mirror","snippet":"Muse"},
          {"type":"url","url":"https://zhuanlan.zhihu.com/p/2092965382621550156","title":"Alexandr Wang谈打造Muse:7个月不足200人 - 知乎","snippet":"Scale AI联合创始人Alexandr Wang加入Meta不到一年。","site_name":"知乎"}
         ]},
        {"index":1,"id":"srvtoolu_2","type":"deepseek_read_url","kind":"fetch","status":"completed",
         "page":{"url":"https://example.org/fetched","title":"Muse fetched"}}
      ]}]},
      "logprobs":null,"finish_reason":"stop"}],
     "usage":{"prompt_tokens":5819,"completion_tokens":23,"total_tokens":5842,
       "server_tool_use":{"tool_search":1,"tool_fetch":0,"tool_image_search":0}}}
    """#
}

/// Answers requests to its own made-up host and keeps what was sent.
private final class RealReplyURLProtocol: URLProtocol, @unchecked Sendable {
    static let host = "gloss-real-reply.example.invalid"

    struct Received {
        var url: String?
        var authorization: String?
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
        let (status, text) = Self.lock.withLock { () -> (Int, String) in
            Self.requests.append(Received(
                url: request.url?.absoluteString,
                authorization: request.value(forHTTPHeaderField: "Authorization")
            ))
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
}
