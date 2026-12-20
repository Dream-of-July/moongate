import XCTest
import MoongateSubtitleTranslation

final class SubtitleTranslationPolicyTests: XCTestCase {
    private let pair = SubtitleTranslationPair(from: "en", to: "zh-Hans")!

    private func readiness(system: SubtitleTranslationReadiness.SystemEvidence,
                           model: SubtitleTranslationAvailability) -> SubtitleTranslationReadiness {
        .init(for: pair, system: system, appleIntelligence: model)
    }

    func testAutomaticUsesOnlyVerifiedLocalRoutesInOrder() {
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        XCTAssertEqual(SubtitleTranslationPolicy.resolve(.automatic, pair: pair, readiness: ready), .local(.system))
        let onlyModel = readiness(system: .selectedStrategy(.unconfirmed), model: .ready)
        XCTAssertEqual(SubtitleTranslationPolicy.resolve(.automatic, pair: pair, readiness: onlyModel), .local(.appleIntelligence))
        let neither = readiness(system: .selectedStrategy(.unsupportedPlatform), model: .modelNotReady)
        XCTAssertEqual(SubtitleTranslationPolicy.resolve(.automatic, pair: pair, readiness: neither),
                       .unavailable(.automatic(system: .unsupportedPlatform, appleIntelligence: .modelNotReady)))
    }

    func testExplicitNeverSubstitutesAnotherRoute() {
        let model = readiness(system: .selectedStrategy(.needsLanguageDownload), model: .ready)
        XCTAssertEqual(SubtitleTranslationPolicy.resolve(.system, pair: pair, readiness: model),
                       .unavailable(.explicit(.system, .needsLanguageDownload)))
        for issue in [SubtitleTranslationAvailability.deviceIneligible, .modelDisabled, .unsupportedPair, .unconfirmed] {
            let system = readiness(system: .selectedStrategy(.ready), model: issue)
            XCTAssertEqual(SubtitleTranslationPolicy.resolve(.appleIntelligence, pair: pair, readiness: system),
                           .unavailable(.explicit(.appleIntelligence, issue)))
            XCTAssertEqual(SubtitleTranslationPolicy.resolve(.configuredAPI, pair: pair, readiness: system),
                           .configuredAPIRequiresAuthorization)
        }
    }

    func testOnlyPackEvidenceAndAnotherPairNeverConferReadiness() {
        let pack = readiness(system: .languagePackOnly, model: .modelDisabled)
        XCTAssertEqual(SubtitleTranslationPolicy.resolve(.system, pair: pair, readiness: pack),
                       .unavailable(.explicit(.system, .unconfirmed)))
        let other = SubtitleTranslationPair(from: "en", to: "zh-Hant")!
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        for evidence in [ready, nil] {
            XCTAssertEqual(SubtitleTranslationPolicy.resolve(.automatic, pair: other, readiness: evidence),
                           .unavailable(.automatic(system: .unconfirmed, appleIntelligence: .unconfirmed)))
        }
    }

    func testSameNormalizedTagIsNoOpButScriptsAndRegionsRemainDistinct() {
        let same = SubtitleTranslationPair(from: " ZH_hAns ", to: "zh-Hans")!
        let differentScript = SubtitleTranslationPair(from: "zh-Hans", to: "zh-Hant")!
        let differentRegion = SubtitleTranslationPair(from: "en-US", to: "en-GB")!
        for preference in SubtitleTranslationPreference.allCases {
            XCTAssertEqual(SubtitleTranslationPolicy.resolve(preference, pair: same), .unchanged)
            XCTAssertNotEqual(SubtitleTranslationPolicy.resolve(preference, pair: differentScript), .unchanged)
            XCTAssertNotEqual(SubtitleTranslationPolicy.resolve(preference, pair: differentRegion), .unchanged)
        }
        for malformed in ["", "en--US", "en-", "en US", "en\nx", "71-ZH", "zh-汉语"] {
            XCTAssertNil(SubtitleTranslationPair(from: malformed, to: "en"))
        }
    }

    func testExecutionUsesChosenEngineAndPreservesCueOrder() async throws {
        let engines = SubtitleTranslationLocalEngines(system: { input, actual in
            XCTAssertEqual(actual, SubtitleTranslationPair(from: "en", to: "zh-Hans"))
            return input.map { "System: \($0)" }
        }, appleIntelligence: { input, _ in input.map { "On device: \($0)" } })
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        let cues = ["If you agree, say yes.", "I don't agree.", "Hmm?"]
        let automatic = try await engines.translate(cues, pair: pair, preference: .automatic, readiness: ready)
        let model = try await engines.translate(cues, pair: pair, preference: .appleIntelligence, readiness: ready)
        XCTAssertEqual(automatic, cues.map { "System: \($0)" })
        XCTAssertEqual(model, cues.map { "On device: \($0)" })
    }

    func testExecutionNeverRetriesFailureOrRunsForNoOpAndAPIRoutes() async throws {
        enum StubFailure: Error { case engine }
        let engines = SubtitleTranslationLocalEngines(system: { _, _ in throw StubFailure.engine },
                                                       appleIntelligence: { _, _ in XCTFail("Unexpected fallback"); return [] })
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        do {
            _ = try await engines.translate(["Original"], pair: pair, preference: .automatic, readiness: ready)
            XCTFail("Expected primary engine error")
        } catch StubFailure.engine {}
        do {
            _ = try await engines.translate(["Original"], pair: pair, preference: .configuredAPI, readiness: ready)
            XCTFail("Expected explicit API handoff refusal")
        } catch SubtitleTranslationLocalEngines.Failure.configuredAPIRequiresAuthorization {}
        let same = SubtitleTranslationPair(from: "en", to: "en")!
        let unchanged = try await engines.translate(["Original"], pair: same, preference: .automatic, readiness: ready)
        let empty = try await engines.translate([], pair: pair, preference: .automatic, readiness: ready)
        XCTAssertEqual(unchanged, ["Original"])
        XCTAssertEqual(empty, [])
    }

    func testUnknownDoesNotCallAnEngineAndCanceledResultIsNotPublished() async throws {
        let engines = SubtitleTranslationLocalEngines(system: { input, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return input
        }, appleIntelligence: { _, _ in XCTFail("Unexpected fallback"); return [] })
        do {
            _ = try await engines.translate(["Original"], pair: pair, preference: .automatic, readiness: nil)
            XCTFail("Expected unconfirmed readiness")
        } catch let issue as SubtitleTranslationUnavailable {
            XCTAssertEqual(issue, .automatic(system: .unconfirmed, appleIntelligence: .unconfirmed))
        }
        let currentPair = pair
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        let canceled = Task {
            try await engines.translate(["Original"], pair: currentPair, preference: .system, readiness: ready)
        }
        do { _ = try await canceled.value; XCTFail("Canceled output must not be returned") }
        catch is CancellationError {}
    }

    func testExecutionRejectsMissingOrBlankCues() async throws {
        let engines = SubtitleTranslationLocalEngines(system: { _, _ in ["Only one"] },
                                                       appleIntelligence: { _, _ in ["First", "  \n"] })
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        for preference in [SubtitleTranslationPreference.system, .appleIntelligence] {
            do {
                _ = try await engines.translate(["First original", "Second original"], pair: pair,
                                               preference: preference, readiness: ready)
                XCTFail("Expected invalid response")
            } catch SubtitleTranslationLocalEngines.Failure.invalidResponse {}
        }
    }
}
