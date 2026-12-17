import XCTest
@testable import MoongateStream

final class SubtitleEndpointTests: XCTestCase {
    func testOldLibraryAndPresets() throws {
        let old = try JSONDecoder().decode(StreamTranslation.self, from: Data(#""DeepSeek""#.utf8))
        XCTAssertEqual(old, .deepSeek)
        XCTAssertEqual(try old.preset?.url().absoluteString, "https://api.deepseek.com/chat/completions")
        XCTAssertNil(StreamTranslation.local.preset)
        XCTAssertFalse(StreamTranslation.original.isCloud)
        for service in StreamTranslation.allCases.filter(\.isCloud) {
            let endpoint = try XCTUnwrap(service.preset)
            XCTAssertEqual(try endpoint.url(), try endpoint.validated().url())
            XCTAssertEqual(try endpoint.request(text: nil, secret: "fixture").httpMethod, "GET")
        }
    }

    func testAddressesAndCredentials() throws {
        for bad in ["http://example.org", "https://user@example.org", "https://example.org?key=x",
                    "https://example.org#bad", "https://example.org/../v1", "https://example.org/v1/messages",
                    "https://example.org/\n", "not a URL"] {
            let endpoint = SubtitleEndpoint(service: .openAI, address: bad, model: "test")
            if bad.hasSuffix("\n") { XCTAssertNoThrow(try endpoint.url()) }
            else { XCTAssertThrowsError(try endpoint.url()) }
        }
        for address in ["https://example.org/prefix", "https://example.org/prefix/v1/", "https://example.org/prefix/v1/chat/completions"] {
            let endpoint = SubtitleEndpoint(service: .openAI, address: address, model: "test")
            XCTAssertEqual(try endpoint.url().path, "/prefix/v1/chat/completions")
            XCTAssertEqual(try endpoint.url(models: true).path, "/prefix/v1/models")
            XCTAssertThrowsError(try endpoint.request(text: "hello", secret: "secret\nheader"))
            let request = try endpoint.request(text: "hello", secret: "fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertNil(request.value(forHTTPHeaderField: "x-api-key"))
            XCTAssertFalse(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("fixture"))
        }
    }

    func testProtocolSpecificHeadersAndBodies() throws {
        for service in StreamTranslation.allCases.filter(\.isCloud) {
            var endpoint = try XCTUnwrap(service.preset)
            let request = try endpoint.request(text: "Hello", secret: "fixture")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["model"] as? String, endpoint.model)
            XCTAssertEqual(request.httpMethod, "POST")
            switch service {
            case .anthropic:
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "fixture")
                XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
                XCTAssertEqual(request.url?.path, "/v1/messages")
                XCTAssertNotNil(body["system"])
                endpoint.address = "https://proxy.example/v1"
                XCTAssertEqual(try endpoint.request(text: nil, secret: "fixture").value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            case .responses:
                XCTAssertEqual(request.url?.path, "/v1/responses")
                XCTAssertEqual(body["input"] as? String, "Hello")
                XCTAssertEqual(body["store"] as? Bool, false)
                XCTAssertNil(body["messages"])
            case .openAI:
                XCTAssertNotNil(body["max_completion_tokens"])
                XCTAssertNil(body["thinking"])
            case .deepSeek:
                XCTAssertNotNil(body["thinking"])
                XCTAssertNotNil(body["max_tokens"])
            default: XCTFail()
            }
        }
    }

    func testRepliesWithoutThoughtsOrTruncatedOutput() throws {
        let cases: [(StreamTranslation, String)] = [
            (.deepSeek, #"{"choices":[{"message":{"reasoning_content":"ignore","content":"你好"}}]}"#),
            (.openAI, #"{"choices":[{"message":{"content":[{"type":"text","text":"你好"}]}}]}"#),
            (.responses, #"{"output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"你好"}]}]}"#),
            (.anthropic, #"{"content":[{"type":"thinking","thinking":"ignore"},{"type":"text","text":"你好"}]}"#)
        ]
        for (service, json) in cases {
            let endpoint = try XCTUnwrap(service.preset)
            XCTAssertEqual(try endpoint.translation(Data(json.utf8)), "你好")
            XCTAssertThrowsError(try endpoint.translation(Data("{}".utf8)))
        }
        XCTAssertThrowsError(try StreamTranslation.openAI.preset?.translation(Data(#"{"choices":[{"finish_reason":"length","message":{"content":"half"}}]}"#.utf8)))
        XCTAssertEqual(try SubtitleEndpoint.models(Data(#"{"data":[{"id":"b"},{"id":"a"},{"id":"b"}]}"#.utf8)), ["a", "b"])
    }
}
