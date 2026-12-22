import XCTest
@testable import MoongateStream

final class StreamTranslationRouteTests: XCTestCase {
    func testStoredProtocolsAndLocalChoicesRoundTripWithoutSubstitution() throws {
        let old: [String: StreamTranslation] = ["仅原文": .original, "系统翻译": .local, "DeepSeek": .deepSeek,
                                                "OpenAI": .openAI, "OpenAI Responses": .responses, "Anthropic": .anthropic]
        for (name, service) in old {
            XCTAssertEqual(try JSONDecoder().decode(StreamTranslation.self, from: JSONEncoder().encode(name)), service)
            XCTAssertEqual(service.rawValue, name)
        }
        for service in StreamTranslation.allCases {
            XCTAssertEqual(try JSONDecoder().decode(StreamTranslation.self, from: JSONEncoder().encode(service)), service)
            if service == .original { XCTAssertNil(service.preference); continue }
            let preference = try XCTUnwrap(service.preference)
            XCTAssertEqual(StreamTranslation(preference: preference, configuredService: service), service)
            XCTAssertEqual(service.isCloud, service.preset != nil)
        }
        XCTAssertNil(StreamTranslation(preference: .configuredAPI, configuredService: nil))
        XCTAssertNil(StreamTranslation(preference: .configuredAPI, configuredService: .automatic))
    }

    @MainActor private func session(_ service: StreamTranslation, runtime: SubtitleTranslationRuntime) throws -> StreamSession {
        let url = try XCTUnwrap(URL(string: "https://media.example/video.mp4"))
        let stream = StreamSession(.init(id: "stream:route", url: url, title: "", added: Date(), translation: service),
                                   localRuntime: runtime)
        stream.nativePlaying = { true }
        return stream
    }

    private var runtime: SubtitleTranslationRuntime {
        .init(readiness: { pair in
            .init(for: pair, system: .languagePackOnly, appleIntelligence: .ready)
        }, engines: .init(system: { _, _ in XCTFail("Pack-only system route was invoked"); return [] },
                          appleIntelligence: { cues, _ in cues.map { .init(id: $0.id, text: "本机译文") } }))
    }

    @MainActor func testAutomaticUsesOnlyLocalModelEvenWithAnAPICallback() async throws {
        let stream = try session(.automatic, runtime: runtime)
        defer { stream.stop() }
        stream.translate = { _ in XCTFail("Unexpected API call"); throw SubtitleEndpoint.Problem.unavailable }
        stream.translateTrack = stream.translate
        stream.allowCloud()
        XCTAssertFalse(stream.cloudEnabled)
        stream.beginSpeechFallback()
        let translated = expectation(description: "Local translation")
        stream.changed = { [weak stream] in
            if stream?.cues.first?.translation != nil { translated.fulfill() }
        }
        stream.receive("The cat jumped over the garden fence.", at: 2.25)
        await fulfillment(of: [translated], timeout: 4)
        XCTAssertEqual(stream.cues.first?.translation, "本机译文")
        XCTAssertEqual(stream.cues.first?.start, 2.25)
        XCTAssertEqual(stream.cues.first?.end, 10.25)
    }

    /// Captions already in Chinese, whatever the script or region tag, are
    /// shown as they are, with no translation and no "unsupported" notice.
    @MainActor func testChineseCaptionsAreLeftAloneQuietly() async throws {
        let looked = expectation(description: "No availability check")
        looked.isInverted = true
        let stream = try session(.local, runtime: .init(readiness: { pair in
            looked.fulfill()
            return .init(for: pair, system: .selectedStrategy(.unsupportedPair), appleIntelligence: .unsupportedPair)
        }, engines: .init(system: { _, _ in XCTFail("Translated Chinese"); return [] },
                          appleIntelligence: { _, _ in XCTFail("Translated Chinese"); return [] })))
        defer { stream.stop() }
        stream.receive("這個問題我們稍後會再詳細說明，請大家先記下來。", at: 1)
        await fulfillment(of: [looked], timeout: 3)
        XCTAssertEqual(stream.message, "")
        XCTAssertNil(stream.cues.first?.translation)
    }

    @MainActor func testSpeechFallbackKeepsApprovedAPIAndStopsOnFailure() async throws {
        let stream = try session(.responses, runtime: runtime)
        defer { stream.stop() }
        stream.beginSpeechFallback()
        stream.receive("One", at: 1)
        XCTAssertTrue(stream.message.contains("配置"))
        var calls = [String]()
        stream.translate = { text in calls.append(text); throw SubtitleEndpoint.Problem.changed }
        stream.receive("Two", at: 2)
        XCTAssertTrue(stream.message.contains("可能产生费用"))
        stream.allowCloud(for: stream.sourceID, endpoint: StreamTranslation.openAI.preset)
        XCTAssertFalse(stream.cloudEnabled)
        XCTAssertTrue(calls.isEmpty)
        stream.allowCloud(for: stream.sourceID, endpoint: StreamTranslation.responses.preset)
        stream.receive("Three", at: 3)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while stream.cloudEnabled && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertFalse(stream.cloudEnabled)
        stream.receive("Four", at: 4)
        XCTAssertEqual(calls, ["Three"])
        XCTAssertEqual(stream.message, SubtitleEndpoint.Problem.changed.errorDescription)
        XCTAssertTrue(stream.cues.compactMap(\.translation).isEmpty)
    }

    func testPhoneRowsUseChineseAndRequireAnExplicitAPI() async throws {
        let rows = await StreamTranslation.rows(source: "en-US", configuredService: nil, runtime: runtime)
        XCTAssertEqual(rows.map(\.id), SubtitleTranslationPreference.allCases)
        XCTAssertEqual(rows.map(\.isSelectable), [true, false, true, false])
        XCTAssertEqual(rows[1].status, "未知")
        let configured = await StreamTranslation.rows(source: nil, configuredService: .anthropic, runtime: runtime)
        XCTAssertEqual(configured.map(\.isSelectable), [false, false, false, true])
        XCTAssertTrue(configured[3].reason.contains("可能产生费用"))
    }
}

extension StreamTranslationRouteTests {
    @MainActor func testApprovedSpeechFallbackUsesThePinnedServiceAndKeepsTheSpeechTime() async throws {
        let service = try XCTUnwrap(StreamTranslation(preference: .configuredAPI, configuredService: .anthropic))
        let stream = try session(service, runtime: runtime)
        defer { stream.stop() }
        let received = expectation(description: "Approved speech translation")
        var sent = [String]()
        stream.translate = { text in sent.append(text); return "已翻译" }
        stream.changed = { [weak stream] in
            if stream?.cues.last?.translation != nil { received.fulfill() }
        }
        XCTAssertTrue(stream.beginCloudOffer())
        stream.allowCloud(for: stream.sourceID, endpoint: service.preset)
        stream.beginSpeechFallback()
        stream.receive("Final speech", at: 12.5)
        await fulfillment(of: [received], timeout: 4)
        XCTAssertEqual(sent, ["Final speech"])
        XCTAssertEqual(stream.cues.last?.start, 12.5)
        XCTAssertEqual(stream.cues.last?.translation, "已翻译")
        XCTAssertEqual(stream.entry.translation, .anthropic)
    }
}
