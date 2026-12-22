import XCTest
@testable import MoongateSubtitleTranslation

final class OnDeviceSubtitleTests: XCTestCase {
    private let pair = SubtitleTranslationPair(from: "ja", to: "zh-Hant")!
    private let input = (7...23).map { SubtitleTranslationCue(id: String($0), text: "Line \($0)") }

    private actor Calls {
        var batches: [[String]] = []
        func record(_ cues: [SubtitleTranslationCue]) { batches.append(cues.map(\.id)) }
    }

    func testContextWindowSplitsOnlyFailingBatchAndReordersByExactID() async throws {
        let calls = Calls()
        let model = OnDeviceSubtitleModel { cues, pair in
            await calls.record(cues)
            XCTAssertEqual(pair.target, "zh-hant")
            if cues.count > 4 { throw SubtitleModelFailure.contextLimit }
            return cues.reversed().map { .init(id: $0.id, text: "譯文 " + $0.id) }
        }
        let output = try await model.translate(input, pair: pair)
        XCTAssertEqual(output, input.map { .init(id: $0.id, text: "譯文 " + $0.id) })
        let batches = await calls.batches
        XCTAssertEqual(batches.map(\.count), [8, 4, 4, 8, 4, 4, 1])
        XCTAssertEqual(batches.last, ["23"])
    }

    func testRefusalAndUnsplittableOverflowStopWithoutReturningAPrefix() async throws {
        for failure in [SubtitleModelFailure.refused, .contextLimit] {
            let calls = Calls()
            let model = OnDeviceSubtitleModel { cues, _ in
                await calls.record(cues)
                if cues[0].id == "7" { return cues }
                throw failure
            }
            do { _ = try await model.translate(input, pair: pair); XCTFail("Partial response escaped") }
            catch { XCTAssertEqual(error as? SubtitleModelFailure, failure) }
            let callsMade = await calls.batches
            XCTAssertEqual(callsMade.map(\.count), failure == .refused ? [8, 8] : [8, 8, 4, 2, 1])
        }
    }

    func testEachModelBatchIsValidatedBeforeStartingAnother() async throws {
        for invalid in ["missing", "duplicate", "empty", "foreign"] {
            let calls = Calls()
            let model = OnDeviceSubtitleModel { cues, _ in
                await calls.record(cues)
                var result = cues
                switch invalid {
                case "missing": result.removeLast()
                case "duplicate": result[0] = result[1]
                case "empty": result[0] = .init(id: result[0].id, text: " \n ")
                default: result[0] = .init(id: "15", text: "Next batch")
                }
                return result
            }
            do { _ = try await model.translate(input, pair: pair); XCTFail(invalid) }
            catch SubtitleTranslationLocalEngines.Failure.invalidResponse {}
            let count = await calls.batches.count
            XCTAssertEqual(count, 1)
        }
    }

    func testCancellationWinsOverOverflowAndStopsNextBatch() async throws {
        let calls = Calls()
        let model = OnDeviceSubtitleModel { cues, _ in
            await calls.record(cues)
            withUnsafeCurrentTask { $0?.cancel() }
            throw SubtitleModelFailure.contextLimit
        }
        let task = Task { try await model.translate(input, pair: pair) }
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        let count = await calls.batches.count
        XCTAssertEqual(count, 1)
    }
}

extension OnDeviceSubtitleTests {
    func testUnknownLanguageMarkersAreNotDirections() {
        for marker in ["auto", "UND", "und-US", "mul", "zxx"] {
            XCTAssertNil(SubtitleTranslationPair(from: marker, to: "en"))
            XCTAssertNil(SubtitleTranslationPair(from: "en", to: marker))
        }
    }

    func testAllCombinationsKeepAvailabilityAndPresentationInSync() throws {
        let states: [SubtitleTranslationAvailability] = [.ready, .needsLanguageDownload, .unsupportedPair,
            .unsupportedPlatform, .deviceIneligible, .modelDisabled, .modelNotReady, .unconfirmed]
        for system in states {
            for model in states {
                let readiness = SubtitleTranslationReadiness(for: pair, system: .selectedStrategy(system), appleIntelligence: model)
                let rows = SubtitleRouteLanguage.zhHans.rows(pair: pair, readiness: readiness, apiConfigured: false)
                XCTAssertEqual(rows.map(\.isSelectable), [system == .ready || model == .ready, system == .ready, model == .ready, false])
                let reversed = try XCTUnwrap(SubtitleTranslationPair(from: pair.target, to: pair.source))
                let stale = SubtitleRouteLanguage.en.rows(pair: reversed, readiness: readiness, apiConfigured: true)
                XCTAssertEqual(stale.map(\.isSelectable), [false, false, false, true])
                XCTAssertEqual(stale[0].status, "Unknown")
            }
        }
    }
}
