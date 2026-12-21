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

    private static let cueA = SubtitleTranslationCue(id: "edition-3/cue-17", text: "If you agree, say yes.")
    private static let cueB = SubtitleTranslationCue(id: "edition-3/cue-18", text: "I don't agree.")
    private static let cueC = SubtitleTranslationCue(id: "edition-3/cue-19", text: "Hmm?")

    func testExecutionUsesChosenEngineAndPreservesCueOrder() async throws {
        let engines = SubtitleTranslationLocalEngines(system: { input, actual in
            XCTAssertEqual(actual, SubtitleTranslationPair(from: "en", to: "zh-Hans"))
            return input.map { .init(id: $0.id, text: "System: \($0.text)") }
        }, appleIntelligence: { input, _ in
            input.map { .init(id: $0.id, text: "On device: \($0.text)") }
        })
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        let cues = [Self.cueA, Self.cueB, Self.cueC]
        let automatic = try await engines.translate(cues, pair: pair, preference: .automatic, readiness: ready)
        let model = try await engines.translate(cues, pair: pair, preference: .appleIntelligence, readiness: ready)
        XCTAssertEqual(automatic, cues.map { .init(id: $0.id, text: "System: \($0.text)") })
        XCTAssertEqual(model, cues.map { .init(id: $0.id, text: "On device: \($0.text)") })
    }

    func testReversedTaggedResultsStayOnOriginalCueAndTimeline() async throws {
        struct TimelineCue: Equatable, Sendable {
            let source: SubtitleTranslationCue
            let speaker: String
            let startMs: Int
            let endMs: Int
        }
        let timeline = [
            TimelineCue(source: Self.cueA, speaker: "A", startMs: 1420, endMs: 2720),
            TimelineCue(source: Self.cueB, speaker: "B", startMs: 3010, endMs: 4070)
        ]
        let expected = [
            SubtitleTranslationCue(id: Self.cueA.id, text: "如果你同意就说好。"),
            SubtitleTranslationCue(id: Self.cueB.id, text: "我不同意。")
        ]
        let engines = SubtitleTranslationLocalEngines(system: { cues, _ in
            XCTAssertEqual(cues, timeline.map(\.source))
            return Array(expected.reversed())
        }, appleIntelligence: { _, _ in XCTFail("Unexpected fallback"); return [] })
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        let ordered = try await engines.translate(timeline.map(\.source), pair: pair, preference: .automatic, readiness: ready)
        XCTAssertEqual(ordered, expected)
        let displayed = zip(timeline, ordered).map { entry in
            XCTAssertEqual(entry.0.source.id, entry.1.id)
            return "\(entry.0.speaker):\(entry.0.startMs)-\(entry.0.endMs):\(entry.1.text)"
        }
        XCTAssertEqual(displayed, ["A:1420-2720:如果你同意就说好。", "B:3010-4070:我不同意。"])
    }

    func testEqualTranslationsOnDifferentCueIDsAreValid() async throws {
        let cueA = SubtitleTranslationCue(id: Self.cueA.id, text: "Yes")
        let cueB = SubtitleTranslationCue(id: Self.cueB.id, text: "Yes")
        let engines = SubtitleTranslationLocalEngines(system: { cues, _ in
            cues.reversed().map { .init(id: $0.id, text: "好") }
        }, appleIntelligence: { _, _ in XCTFail("Unexpected fallback"); return [] })
        let output = try await engines.translate([cueA, cueB], pair: pair, preference: .system,
                                                  readiness: readiness(system: .selectedStrategy(.ready), model: .unconfirmed))
        XCTAssertEqual(output, [.init(id: cueA.id, text: "好"), .init(id: cueB.id, text: "好")])
    }

    func testExecutionNeverRetriesFailureOrRunsForNoOpAndAPIRoutes() async throws {
        enum StubFailure: Error { case engine }
        let engines = SubtitleTranslationLocalEngines(system: { _, _ in throw StubFailure.engine },
                                                       appleIntelligence: { _, _ in XCTFail("Unexpected fallback"); return [] })
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        do {
            _ = try await engines.translate([Self.cueA], pair: pair, preference: .automatic, readiness: ready)
            XCTFail("Expected primary engine error")
        } catch StubFailure.engine {}
        do {
            _ = try await engines.translate([Self.cueA], pair: pair, preference: .configuredAPI, readiness: ready)
            XCTFail("Expected explicit API handoff refusal")
        } catch SubtitleTranslationLocalEngines.Failure.configuredAPIRequiresAuthorization {}
        let same = SubtitleTranslationPair(from: "en", to: "en")!
        let unchanged = try await engines.translate([Self.cueA], pair: same, preference: .automatic, readiness: ready)
        let empty = try await engines.translate([], pair: pair, preference: .automatic, readiness: ready)
        XCTAssertEqual(unchanged, [Self.cueA])
        XCTAssertEqual(empty, [])
    }

    func testUnknownDoesNotCallAnEngineAndCanceledResultIsNotPublished() async throws {
        let engines = SubtitleTranslationLocalEngines(system: { input, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return Array(input.reversed())
        }, appleIntelligence: { _, _ in XCTFail("Unexpected fallback"); return [] })
        do {
            _ = try await engines.translate([Self.cueA], pair: pair, preference: .automatic, readiness: nil)
            XCTFail("Expected unconfirmed readiness")
        } catch let issue as SubtitleTranslationUnavailable {
            XCTAssertEqual(issue, .automatic(system: .unconfirmed, appleIntelligence: .unconfirmed))
        }
        let currentPair = pair
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        let request = [Self.cueA, Self.cueB]
        let canceled = Task {
            try await engines.translate(request, pair: currentPair, preference: .system, readiness: ready)
        }
        do { _ = try await canceled.value; XCTFail("Canceled output must not be returned") }
        catch is CancellationError {}
    }

    func testAlreadyCanceledBatchCannotInvokeEitherEngine() async throws {
        let engines = SubtitleTranslationLocalEngines(system: { _, _ in XCTFail("Canceled request ran"); return [] },
                                                       appleIntelligence: { _, _ in XCTFail("Canceled request ran"); return [] })
        let pair = self.pair
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        let request = [Self.cueA]
        let canceled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await engines.translate(request, pair: pair, preference: .automatic, readiness: ready)
        }
        do { _ = try await canceled.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
    }

    func testExecutionRejectsMissingBlankDuplicateAndUnexpectedCuesAtomically() async throws {
        let a = SubtitleTranslationCue(id: Self.cueA.id, text: "一")
        let b = SubtitleTranslationCue(id: Self.cueB.id, text: "二")
        let invalidResults = [
            [a],
            [a, .init(id: b.id, text: "  \n")],
            [a, .init(id: a.id, text: "Duplicated ID")],
            [a, .init(id: "edition-4/cue-18", text: "Equal-count replacement")],
            [a, .init(id: "   ", text: "Blank ID")]
        ]
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        for result in invalidResults {
            let engines = SubtitleTranslationLocalEngines(system: { _, _ in result },
                                                           appleIntelligence: { _, _ in XCTFail("Unexpected fallback"); return [] })
            do {
                _ = try await engines.translate([Self.cueA, Self.cueB], pair: pair, preference: .automatic, readiness: ready)
                XCTFail("An invalid response must not return any translated cue")
            } catch SubtitleTranslationLocalEngines.Failure.invalidResponse {}
        }
    }

    func testBlankOrDuplicateRequestIDNeverReachesEngine() async throws {
        let engines = SubtitleTranslationLocalEngines(system: { _, _ in XCTFail("Invalid input ran"); return [] },
                                                       appleIntelligence: { _, _ in XCTFail("Invalid input ran"); return [] })
        let ready = readiness(system: .selectedStrategy(.ready), model: .ready)
        for cues in [[Self.cueA, .init(id: " \n", text: "Other")],
                     [Self.cueA, .init(id: Self.cueA.id, text: "Other")],
                     [.init(id: "cue-\u{00E9}", text: "First"), .init(id: "cue-e\u{0301}", text: "Other")]] {
            do {
                _ = try await engines.translate(cues, pair: pair, preference: .automatic, readiness: ready)
                XCTFail("Expected invalid caller IDs")
            } catch SubtitleTranslationLocalEngines.Failure.invalidInput {}
        }
    }

    func testResponseIDMustExactlyEchoRequestSpelling() async throws {
        let id = "cue-\u{00E9}"
        let changed = "cue-e\u{0301}"
        XCTAssertEqual(id, changed) // Swift String canonical equivalence is not cue identity.
        let engines = SubtitleTranslationLocalEngines(system: { _, _ in [.init(id: changed, text: "一")] },
                                                       appleIntelligence: { _, _ in XCTFail("Unexpected fallback"); return [] })
        do {
            _ = try await engines.translate([.init(id: id, text: "First")], pair: pair, preference: .system,
                                            readiness: readiness(system: .selectedStrategy(.ready), model: .unconfirmed))
            XCTFail("Opaque IDs are compared byte for byte")
        } catch SubtitleTranslationLocalEngines.Failure.invalidResponse {}
    }
}
