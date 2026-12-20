import XCTest
@testable import MoongateCore

/// The readability pass against the cross-platform contract
/// `Tests/fixtures/readability-pass.json` (the C# test loads the same file),
/// plus its invariants, the measuring helper and the source-side fix that keeps
/// a closing quote with its sentence.
final class SubtitleReadabilityPassTests: XCTestCase {
    private typealias Pass = SubtitleReadabilityPass

    private struct Fixture: Decodable {
        struct Constants: Decodable {
            let cjkCharactersPerSecond: Double
            let cjkMinimumDurationSeconds: Double
            let otherCharactersPerSecond: Double
            let otherMinimumDurationSeconds: Double
            let maximumRequiredSeconds: Double
            let minimumGapSeconds: Double
            let maximumExtensionSeconds: Double
            let borrowMaximumGapSeconds: Double
            let maximumBorrowSeconds: Double
            let mergeBelowDurationSeconds: Double
            let mergeBelowRequiredRatio: Double
            let mergeMaximumGapSeconds: Double
            let mergeMaximumCJKVisibleCount: Int
            let mergeMaximumOtherVisibleCount: Int
            let mergeMaximumSpanSeconds: Double
        }

        struct Cue: Decodable {
            let startMs: Int
            let endMs: Int
            let source: String
            let translation: String?

            var value: SubtitleReadabilityPass.Cue {
                .init(startMilliseconds: startMs, endMilliseconds: endMs, source: source, translation: translation)
            }
        }

        struct Case: Decodable {
            let name: String
            let targetLanguage: String
            let keepsLineStructure: Bool
            let stableOnReapply: Bool
            let input: [Cue]
            let expected: [Cue]
        }

        let constants: Constants
        let cases: [Case]
    }

    private func fixture() throws -> Fixture {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/fixtures/readability-pass.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    // MARK: Contract

    func testConstantsMatchCrossPlatformFixture() throws {
        let expected = try fixture().constants
        let actual = Pass.Constants.standard
        XCTAssertEqual(actual.cjkCharactersPerSecond, expected.cjkCharactersPerSecond)
        XCTAssertEqual(actual.cjkMinimumDurationSeconds, expected.cjkMinimumDurationSeconds)
        XCTAssertEqual(actual.otherCharactersPerSecond, expected.otherCharactersPerSecond)
        XCTAssertEqual(actual.otherMinimumDurationSeconds, expected.otherMinimumDurationSeconds)
        XCTAssertEqual(actual.maximumRequiredSeconds, expected.maximumRequiredSeconds)
        XCTAssertEqual(actual.minimumGapSeconds, expected.minimumGapSeconds)
        XCTAssertEqual(actual.maximumExtensionSeconds, expected.maximumExtensionSeconds)
        XCTAssertEqual(actual.borrowMaximumGapSeconds, expected.borrowMaximumGapSeconds)
        XCTAssertEqual(actual.maximumBorrowSeconds, expected.maximumBorrowSeconds)
        XCTAssertEqual(actual.mergeBelowDurationSeconds, expected.mergeBelowDurationSeconds)
        XCTAssertEqual(actual.mergeBelowRequiredRatio, expected.mergeBelowRequiredRatio)
        XCTAssertEqual(actual.mergeMaximumGapSeconds, expected.mergeMaximumGapSeconds)
        XCTAssertEqual(actual.mergeMaximumCJKVisibleCount, expected.mergeMaximumCJKVisibleCount)
        XCTAssertEqual(actual.mergeMaximumOtherVisibleCount, expected.mergeMaximumOtherVisibleCount)
        XCTAssertEqual(actual.mergeMaximumSpanSeconds, expected.mergeMaximumSpanSeconds)
    }

    func testFixtureCasesProduceExpectedCues() throws {
        let cases = try fixture().cases
        XCTAssertGreaterThanOrEqual(cases.count, 12)
        for item in cases {
            let actual = Pass.apply(
                item.input.map(\.value),
                targetLanguage: item.targetLanguage,
                keepsLineStructure: item.keepsLineStructure
            )
            XCTAssertEqual(actual, item.expected.map(\.value), "case \(item.name)")
        }
    }

    func testReapplyingThePassChangesNothingUnlessACapWasBinding() throws {
        for item in try fixture().cases where item.stableOnReapply {
            let once = Pass.apply(
                item.input.map(\.value),
                targetLanguage: item.targetLanguage,
                keepsLineStructure: item.keepsLineStructure
            )
            let twice = Pass.apply(once, targetLanguage: item.targetLanguage, keepsLineStructure: item.keepsLineStructure)
            XCTAssertEqual(twice, once, "case \(item.name)")
        }
    }

    // MARK: Invariants on generated input

    /// Deterministic generator (no system randomness), so a failure reproduces.
    private struct Generator {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    private func generatedCues(seed: UInt64) -> [Pass.Cue] {
        var generator = Generator(state: seed)
        let hanzi = Array("今天我们一起做小机器人它只用一节电池还能走路")
        let words = ["battery", "robot", "walks", "today", "we", "build", "a", "tiny", "one"]
        let punctuation = ["”", "。", "...", "?!", "—"]
        var cues: [Pass.Cue] = []
        var clock = 0
        for _ in 0..<(8 + generator.next(40)) {
            clock += [0, 0, 40, 90, 200, 400, 900, 2500][generator.next(8)]
            let duration = [120, 250, 400, 650, 900, 1400, 2600, 5200][generator.next(8)]
            let kind = generator.next(12)
            var translation: String?
            var source = (0..<(1 + generator.next(9))).map { _ in words[generator.next(words.count)] }.joined(separator: " ")
            if kind == 0 {
                source = punctuation[generator.next(punctuation.count)]
                translation = generator.next(2) == 0 ? source : nil
            } else if kind != 1 {
                translation = String((0..<(1 + generator.next(30))).map { _ in hanzi[generator.next(hanzi.count)] })
                if generator.next(5) == 0 { translation? += "。" }
            }
            if generator.next(9) == 0 { source += "\nsecond line" }
            cues.append(.init(startMilliseconds: clock, endMilliseconds: clock + duration, source: source, translation: translation))
            clock += duration
        }
        return cues
    }

    private func letters(_ cues: [Pass.Cue], _ text: (Pass.Cue) -> String) -> String {
        cues.map(text).joined().filter { !$0.isWhitespace }
    }

    func testPassNeverDropsTextMovesAStartEarlierOrCreatesOverlap() {
        for seed in 1...300 {
            let input = generatedCues(seed: UInt64(seed))
            for lyrics in [false, true] {
                let tracked = Pass.applyTracked(input, targetLanguage: "zh-Hans", keepsLineStructure: lyrics, constants: .standard)
                let output = tracked.map(\.cue)
                let context = "seed \(seed) lyrics \(lyrics)"
                XCTAssertLessThanOrEqual(output.count, input.count, context)
                XCTAssertEqual(tracked.flatMap(\.origins), Array(input.indices), "every input cue is accounted for once, \(context)")
                XCTAssertEqual(letters(output) { $0.source }, letters(input) { $0.source }, context)
                // A source-only cue has no translation line, so compare what the viewer reads.
                XCTAssertEqual(
                    letters(output) { $0.translation ?? "" }.filter { $0.isLetter },
                    letters(input) { $0.translation ?? "" }.filter { $0.isLetter },
                    context
                )
                for item in tracked {
                    XCTAssertGreaterThanOrEqual(item.cue.startMilliseconds, input[item.origins[0]].startMilliseconds, context)
                    XCTAssertGreaterThanOrEqual(item.cue.endMilliseconds, input[item.origins[item.origins.count - 1]].endMilliseconds, context)
                }
                for index in output.indices.dropFirst() {
                    XCTAssertLessThanOrEqual(output[index - 1].endMilliseconds, output[index].startMilliseconds, "overlap, \(context)")
                }
                if lyrics {
                    // A punctuation-only cue is folded or left alone; spoken lines keep their count.
                    XCTAssertEqual(
                        output.filter { !Pass.isPunctuationOnly($0) }.count,
                        input.filter { !Pass.isPunctuationOnly($0) }.count,
                        "lyrics are never merged, \(context)"
                    )
                }
            }
        }
    }

    func testPassIsIdempotentWhenNoCapBinds() {
        // With the per-run caps out of the way the pass must be a fixed point.
        var constants = Pass.Constants.standard
        constants.maximumExtensionSeconds = 1000
        constants.maximumBorrowSeconds = 1000
        for seed in 1...300 {
            let input = generatedCues(seed: UInt64(seed))
            for target in ["zh-Hans", "en"] {
                let once = Pass.apply(input, targetLanguage: target, constants: constants)
                let twice = Pass.apply(once, targetLanguage: target, constants: constants)
                XCTAssertEqual(twice, once, "seed \(seed) target \(target)")
            }
        }
    }

    // MARK: Measures

    func testVisibleCountSkipsWhitespaceAndPunctuation() {
        XCTAssertEqual(Pass.visibleCount("它只用一节电池，还能走路。"), 11)
        XCTAssertEqual(Pass.visibleCount("Hello, world!"), 10)
        XCTAssertEqual(Pass.visibleCount(" ”…— "), 0)
        XCTAssertEqual(Pass.visibleCount("3.5 km"), 4)
    }

    func testRequiredTimeFollowsTargetScriptAndClamps() {
        func required(_ translation: String?, source: String = "", target: String?) -> Int {
            Pass.requiredMilliseconds(
                for: .init(startMilliseconds: 0, endMilliseconds: 0, source: source, translation: translation),
                targetLanguage: target
            )
        }
        XCTAssertEqual(required("好", target: "zh-Hans"), 900)
        XCTAssertEqual(required(String(repeating: "字", count: 22), target: "ja"), 2000)
        XCTAssertEqual(required(String(repeating: "字", count: 200), target: "ko"), 6000)
        XCTAssertEqual(required("Hi", target: "en"), 800)
        XCTAssertEqual(required(String(repeating: "a", count: 42), target: "fr"), 2000)
        // No translation: the source text decides, whatever the target is.
        XCTAssertEqual(required(nil, source: String(repeating: "a", count: 42), target: "zh-Hans"), 2000)
        XCTAssertEqual(required(nil, source: String(repeating: "字", count: 22), target: "en"), 2000)
    }

    // MARK: Source side: closers stay with their sentence

    func testLongNonRollingCueEndingInQuoteDoesNotYieldPunctuationOnlyCue() {
        let cues = [
            SubtitleCue(
                index: 1,
                start: "00:00:01,000",
                end: "00:00:09,000",
                text: "He looked at the crowd for a while and then he said, “We are going to finish this whole project before the end of the year.”"
            ),
            SubtitleCue(index: 2, start: "00:00:09,500", end: "00:00:11,000", text: "Nobody answered.")
        ]
        let cleaned = cleanCues(cues)
        XCTAssertGreaterThan(cleaned.count, 2, "the long cue is still split for readability")
        for cue in cleaned {
            XCTAssertTrue(cue.text.contains { $0.isLetter || $0.isNumber }, "punctuation-only cue: \(cue.text)")
        }
        XCTAssertTrue(cleaned.contains { $0.text.hasSuffix("year.”") }, "the closing quote stays with its sentence")
        XCTAssertEqual(
            cleaned.map(\.text).joined(separator: " "),
            cues.map(\.text).joined(separator: " "),
            "no text is lost or reordered"
        )
    }

    // MARK: translate() writes the SRT and the subtitle document from the same cues

    func testTranslateAppliesThePassBeforeWritingSRTAndSidecar() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-readability-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("Talk [abc123].en.srt")
        let sourceCues = [
            SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:03,000", text: "He said it was over."),
            SubtitleCue(index: 2, start: "00:00:03,000", end: "00:00:03,180", text: "”"),
            SubtitleCue(index: 3, start: "00:00:03,400", end: "00:00:03,900", text: "Today we build a tiny robot together."),
            SubtitleCue(index: 4, start: "00:00:05,000", end: "00:00:05,300", text: "Good."),
            SubtitleCue(index: 5, start: "00:00:05,350", end: "00:00:06,250", text: "Then it walked away.")
        ]
        try serializeSRT(sourceCues).write(to: source, atomically: true, encoding: .utf8)
        let translations = [
            "He said it was over.": "他说结束了",
            "”": "”",
            "Today we build a tiny robot together.": "今天我们一起做小机器人",
            "Good.": "好",
            "Then it walked away.": "这是九个字的字幕啊"
        ]
        let translator = ConfiguredTranslator(
            settings: GoldenTranslationFixture.settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, _, userContent, _, _ in
                let lines = userContent.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
                    let parts = line.split(separator: "|", maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { return String(line) }
                    return "\(parts[0])|\(translations[parts[1]] ?? "")"
                }
                return ModelReply(text: lines.joined(separator: "\n"), reachedOutputLimit: false)
            }
        )
        let output = try await translator.translate(
            srtFile: source,
            style: .bilingual,
            context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
            control: nil,
            progress: { _ in }
        )

        let cues = parseSRT(try String(contentsOf: output, encoding: .utf8))
        XCTAssertEqual(cues.map(\.index), [1, 2, 3], "the quote is folded and the one-character cue merged")
        XCTAssertEqual(cues[0].text, "他说结束了”\nHe said it was over.”")
        // Cleaning runs first (it gives the quote cue its minimum length); the folded cue covers that time.
        let cleaned = cleanCues(sourceCues)
        XCTAssertEqual(cleaned.count, 5)
        XCTAssertEqual(cues[0].end, cleaned[1].end)
        XCTAssertEqual(cues[1].text, "今天我们一起做小机器人\nToday we build a tiny robot together.")
        XCTAssertEqual(cues[1].start, "00:00:03,400")
        XCTAssertEqual(cues[1].end, "00:00:04,400", "extended into the silence after it")
        XCTAssertEqual(cues[2].text, "好 这是九个字的字幕啊\nGood. Then it walked away.")
        XCTAssertEqual(cues[2].start, "00:00:05,000")
        // Cleaning leaves the last cue 0.65 s (5.600–6.250); it first gets the 0.9 s it
        // needs, then the 0.6 s cue before it is merged into it.
        XCTAssertEqual(cues[2].end, "00:00:06,500")

        // The subtitle document carries the same cues, to the millisecond.
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: output)
        let document = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf: sidecar)))
        XCTAssertEqual(document.cues.count, cues.count)
        XCTAssertEqual(Data(SubtitleExport.srt(document, content: .bilingual).utf8), try Data(contentsOf: output))
        XCTAssertEqual(document.cues[2].original, "Good. Then it walked away.")
        XCTAssertEqual(document.cues[2].translation, "好 这是九个字的字幕啊")
    }

    func testReadabilityDoesNotMoveAnUnchangedShortReplyIntoThePreviousLine() {
        let first = SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:01,400", text: "회의를 준비했습니다")
        let reply = SubtitleCue(index: 2, start: "00:00:01,400", end: "00:00:01,800", text: "네?")
        let raw = [first, reply]
        let translated = [(text: "准备好了", usedSourceFallback: false), (text: "嗯？", usedSourceFallback: false)]
        func apply(_ cues: [SubtitleCue], source: [SubtitleCue], keepsLines: Bool = false) -> ([SubtitleCue], [[Int]]) {
            let result = Pass.applyTrackingOrigins(cues: cues, translatedLines: translated,
                targetLanguage: "zh-Hans", keepsLineStructure: keepsLines, sourceForShortReplies: source)
            return (result.cues, result.origins)
        }

        let (fixed, origins) = apply(raw, source: raw)
        XCTAssertEqual(origins, [[0], [1]])
        XCTAssertEqual(fixed.map(\.start), raw.map(\.start))
        XCTAssertEqual(fixed.map(\.end), raw.map(\.end))
        XCTAssertEqual(fixed.map(\.text), raw.map(\.text))
        XCTAssertEqual(apply(raw, source: []).1, [[0, 1]], "ordinary readability still merges")
        // A different source clock cannot authorize this reply's window.
        let retimed = SubtitleCue(index: 2, start: "00:00:01,500", end: reply.end, text: reply.text)
        XCTAssertEqual(apply(raw, source: [first, retimed]).1, [[0, 1]])
        let fragment = SubtitleCue(index: 2, start: reply.start, end: reply.end, text: "and")
        XCTAssertEqual(apply([first, fragment], source: [first, fragment]).1, [[0, 1]])
        XCTAssertGreaterThan(apply(raw, source: raw, keepsLines: true).0[1].end, reply.end,
            "the lyrics path retains its pre-existing extension")
    }

    func testConfiguredTranslationKeepsShortReplyOutOfEarlierBilingualCue() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-short-reply-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("talk.ko.srt")
        let original = [
            SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:01,400", text: "회의를 준비했습니다"),
            SubtitleCue(index: 2, start: "00:00:01,400", end: "00:00:01,800", text: "네?")
        ]
        let raw = serializeSRT(original)
        try raw.write(to: source, atomically: true, encoding: .utf8)
        let translator = ConfiguredTranslator(
            settings: GoldenTranslationFixture.settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, _, _, _, _ in
                ModelReply(text: "1|准备好了\n2|嗯？", reachedOutputLimit: false)
            }
        )
        let output = try await translator.translate(srtFile: source, style: .bilingual,
            context: TranslationContext(sourceLanguage: "ko", targetLanguage: "zh-Hans"),
            control: nil, progress: { _ in })
        let cues = parseSRT(try String(contentsOf: output, encoding: .utf8))
        XCTAssertEqual(cues.map(\.start), original.map(\.start))
        XCTAssertEqual(cues.map(\.end), original.map(\.end))
        XCTAssertEqual(cues.map(\.text), ["准备好了\n회의를 준비했습니다", "嗯？\n네?"])
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), raw)
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: output)
        let document = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf: sidecar)))
        XCTAssertEqual(document.cues.map(\.original), original.map(\.text))
        XCTAssertEqual(document.cues.map(\.voice), [nil, nil])
    }

    // MARK: Measuring helper

    private let reportSRT = """
    1
    00:00:01,000 --> 00:00:03,000
    欢迎回到频道
    Welcome back to the channel.

    2
    00:00:03,000 --> 00:00:03,180
    ”
    ”

    3
    00:00:03,400 --> 00:00:03,900
    今天我们一起做小机器人
    Today we build a tiny robot together.

    4
    00:00:05,000 --> 00:00:05,400
    好
    Good.

    5
    00:00:06,000 --> 00:00:08,000
    Ignition sequence start.

    """

    func testReportCountsUnreadableCues() {
        let summary = SubtitleReadabilityReport.summarize(srt: reportSRT, bilingual: true)
        XCTAssertEqual(summary.cueCount, 5)
        XCTAssertEqual(summary.shortDurationCount, 3)
        XCTAssertEqual(summary.tinyTextCount, 2, "the lone quote and the one-character cue")
        XCTAssertEqual(summary.punctuationOnlyCount, 1)
        XCTAssertEqual(summary.above11CpsCount, 1)
        XCTAssertEqual(summary.above14CpsCount, 1)
        XCTAssertEqual(summary.worst.count, 5)
        XCTAssertEqual(summary.worst[0], .init(index: 3, start: 3.4, duration: 0.5, cps: 22, text: "今天我们一起做小机器人"))
        XCTAssertEqual(summary.worst[1].index, 5, "a source-only cue is measured on its source text")
        XCTAssertEqual(summary.worst[1].cps, 10.5)
        XCTAssertTrue(summary.jsonString().contains("\"above11CpsCount\" : 1"))

        // Without --bilingual the whole text is the reading text.
        let flat = SubtitleReadabilityReport.summarize(srt: reportSRT, bilingual: false)
        XCTAssertEqual(flat.cueCount, 5)
        XCTAssertEqual(flat.above14CpsCount, 2)
    }

    func testPassOnExistingSRTFoldsExtendsAndKeepsBilingualLayout() {
        let output = SubtitleReadabilityReport.applyPass(toSRT: reportSRT, targetLanguage: "zh-Hans", bilingual: true)
        let cues = parseSRT(output)
        XCTAssertEqual(cues.map(\.index), [1, 2, 3, 4])
        XCTAssertEqual(cues[0].text, "欢迎回到频道”\nWelcome back to the channel.”")
        XCTAssertEqual(cues[0].end, "00:00:03,180")
        XCTAssertEqual(cues[1].end, "00:00:04,400", "11 characters get the 1.0 s they need")
        XCTAssertEqual(cues[2].text, "好\nGood.")
        XCTAssertEqual(cues[2].end, "00:00:05,900")
        XCTAssertEqual(cues[3].text, "Ignition sequence start.")

        let before = SubtitleReadabilityReport.summarize(srt: reportSRT, bilingual: true)
        let after = SubtitleReadabilityReport.summarize(srt: output, bilingual: true)
        XCTAssertEqual(after.punctuationOnlyCount, 0)
        XCTAssertLessThan(after.shortDurationCount, before.shortDurationCount)
        XCTAssertEqual(after.above11CpsCount, 0)
        XCTAssertEqual(
            SubtitleReadabilityReport.applyPass(toSRT: output, targetLanguage: "zh-Hans", bilingual: true),
            output,
            "running it again changes nothing"
        )
    }
}
