import XCTest
@testable import MoongateCore

final class StrandedWordsTests: XCTestCase {
    private func cue(_ index: Int, _ start: String, _ end: String, _ text: String) -> SubtitleCue {
        SubtitleCue(index: index, start: "00:00:\(start)", end: "00:00:\(end)", text: text)
    }

    func testAWordThatStartsAClauseJoinsTheLineAfterIt() {
        // As recognised in a real interview: "in" alone for 0.7 s, a 0.2 s pause, then its clause.
        let merged = StrandedWords.merge([
            cue(1, "01,000", "02,900", "the interest governments have in nuclear weapons,"),
            cue(2, "02,924", "03,594", "in"),
            cue(3, "03,815", "06,304", "weapons of mass destruction, right?"),
            cue(4, "06,436", "10,744", "And in locations on this planet")
        ])
        XCTAssertEqual(merged.map(\.text), [
            "the interest governments have in nuclear weapons,",
            "in weapons of mass destruction, right?",
            "And in locations on this planet"
        ])
        XCTAssertEqual(merged[1].start, "00:00:02,924", "the merged line starts with its first word")
        XCTAssertEqual(merged[1].end, "00:00:06,304")
        XCTAssertEqual(merged.map(\.index), [1, 2, 3])
    }

    func testAWordThatEndsASentenceClosesTheLineBefore() {
        let merged = StrandedWords.merge([
            cue(1, "01,000", "03,000", "I have to say I was really"),
            cue(2, "03,080", "04,350", "surprised."),
            cue(3, "04,400", "06,000", "I was in 2019,")
        ])
        XCTAssertEqual(merged.map(\.text), ["I have to say I was really surprised.", "I was in 2019,"])
        XCTAssertEqual(merged[0].end, "00:00:04,350")
    }

    func testAShortSentenceOfItsOwnStays() {
        let cues = [
            cue(1, "01,000", "03,000", "That is the whole point."),
            cue(2, "03,000", "03,850", "Exactly."),
            cue(3, "03,850", "06,000", "And I'm sure we'll get into it.")
        ]
        XCTAssertEqual(StrandedWords.merge(cues).map(\.text), cues.map(\.text))
    }

    func testARunOfFragmentsGathersIntoTheLineTheyStart() {
        let merged = StrandedWords.merge([
            cue(1, "01,000", "02,000", "We knew it."),
            cue(2, "02,100", "02,600", "so"),
            cue(3, "02,700", "03,200", "the"),
            cue(4, "03,300", "05,000", "thing is that nobody asked.")
        ])
        XCTAssertEqual(merged.map(\.text), ["We knew it.", "so the thing is that nobody asked."])
        XCTAssertEqual(merged[1].start, "00:00:02,100")
    }

    func testALongPauseKeepsThemApart() {
        let cues = [
            cue(1, "01,000", "02,000", "Welcome back."),
            cue(2, "02,600", "03,580", "Thank"),
            cue(3, "05,090", "07,000", "you. Thank you for having me.")
        ]
        XCTAssertEqual(StrandedWords.merge(cues).map(\.text), cues.map(\.text))
    }

    func testAMergedLineIsNeverLongerThanALineIsRead() {
        let cues = [
            cue(1, "01,000", "02,000", "We knew it."),
            cue(2, "02,100", "02,600", "and"),
            cue(3, "02,700", "11,500", "then it went on for a very long time without a single pause at all")
        ]
        XCTAssertEqual(StrandedWords.merge(cues).map(\.text), cues.map(\.text))
    }

    func testChineseJapaneseAndKoreanAreLeftToTheirOwnPass() {
        let cues = [
            cue(1, "01,000", "01,600", "好"),
            cue(2, "01,700", "03,000", "我们继续")
        ]
        XCTAssertEqual(StrandedWords.merge(cues).map(\.text), cues.map(\.text))
    }

    func testWordTimesAreKeptOnlyWhenBothPartsHaveThem() {
        let timed = SubtitleCue(
            index: 1, start: "00:00:01,000", end: "00:00:01,500", text: "in",
            sourceFragments: [SubtitleCueSourceFragment(startSeconds: 1.0, endSeconds: 1.5, text: "in")]
        )
        let untimed = cue(2, "01,600", "03,000", "the end of it all.")
        let merged = StrandedWords.merge([timed, untimed])
        XCTAssertEqual(merged.map(\.text), ["in the end of it all."])
        XCTAssertTrue(merged[0].sourceFragments.isEmpty)
    }

    func testAnExactSourceReplyPreventsAJoinFromEitherDirection() {
        let statement = cue(1, "01,000", "02,500", "We can start the workshop")
        let reply = cue(2, "02,550", "02,950", "Huh?")
        let prefix = cue(1, "02,000", "02,500", "in")
        for first in [statement, prefix] {
            let input = [first, reply]
            let positions = SubtitleReadabilityPass.unchangedShortReplyPositions(in: input, source: input)
            XCTAssertEqual(positions, [1])
            XCTAssertEqual(StrandedWords.merge(input, preserving: positions).map(\.text), input.map(\.text))
            XCTAssertEqual(StrandedWords.merge(input, preserving: positions).map(\.start), input.map(\.start))
            XCTAssertEqual(StrandedWords.merge(input).map(\.start), [first.start])
            let changedClock = cue(2, "02,570", "02,950", "Huh?")
            let noProof = SubtitleReadabilityPass.unchangedShortReplyPositions(in: input, source: [first, changedClock])
            XCTAssertTrue(noProof.isEmpty)
            XCTAssertEqual(StrandedWords.merge(input, preserving: noProof).count, 1)
        }
    }

    // MARK: - In the translation

    func testRecognisedEnglishIsTranslatedWithTheFragmentInItsLine() async throws {
        let requests = try await translationRequests(file: "talk.local-asr.en.srt")
        XCTAssertTrue(requests.contains("2|in weapons of mass destruction, right?"), requests)
        XCTAssertFalse(requests.contains("|in\n"), requests)
    }

    func testAPersonsSubtitlesKeepTheirLines() async throws {
        let requests = try await translationRequests(file: "talk.en.srt")
        XCTAssertTrue(requests.contains("2|in\n"), requests)
    }

    func testMachineRecognitionKeepsIndependentlyTimedReplyThroughTranslationAndExport() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-reply-windows-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("workshop.local-asr.en.srt")
        let originals = [
            cue(1, "01,000", "02,500", "We can start the workshop"),
            cue(2, "02,550", "02,950", "Huh?"),
            SubtitleCue(index: 3, start: "00:25:10,000", end: "00:25:11,680", text: "We checked the lighting"),
            SubtitleCue(index: 4, start: "00:25:11,730", end: "00:25:12,130", text: "Yes?"),
            SubtitleCue(index: 5, start: "00:50:40,000", end: "00:50:41,490", text: "We saved the last recording"),
            SubtitleCue(index: 6, start: "00:50:41,540", end: "00:50:41,940", text: "Huh?")
        ]
        // These clocks are independently authored source intervals, not discovered
        // by choosing nearby output. The repeated reply stays two distinct events.
        let expected = [originals[1], originals[3], originals[5]]
        let raw = serializeSRT(originals)
        try raw.write(to: source, atomically: true, encoding: .utf8)
        let observed = RequestLog()
        let translator = ConfiguredTranslator(
            settings: AppSettings(
                translationEngine: .anthropicCompatible,
                translationBaseURL: "https://example.invalid",
                translationModel: "test-model",
                translationAuthToken: "token",
                smartTranslationPromptsEnabled: false
            ),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, system, user, _, _ in
                // No service calls, advice, or synthetic replacement of source timing.
                if (system ?? "").contains("待断句文本") {
                    return ModelReply(text: "", reachedOutputLimit: false)
                }
                await observed.add(user)
                let text = user.split(separator: "\n").compactMap { row -> String? in
                    let fields = row.split(separator: "|", maxSplits: 1)
                    guard fields.count == 2, Int(fields[0]) != nil else { return nil }
                    let translation: String
                    switch fields[1] {
                    case "Huh?": translation = "嗯？"
                    case "Yes?": translation = "是吗？"
                    default: translation = "我听到了"
                    }
                    return "\(fields[0])|\(translation)"
                }.joined(separator: "\n")
                return ModelReply(text: text, reachedOutputLimit: false)
            }
        )
        let output = try await translator.translate(srtFile: source, style: .bilingual,
            context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
            control: nil, progress: { _ in })
        let sent = await observed.all()
        XCTAssertEqual(sent.split(separator: "\n").filter { $0.hasSuffix("|Huh?") }.count, 2)
        XCTAssertEqual(sent.split(separator: "\n").filter { $0.hasSuffix("|Yes?") }.count, 1)
        let cues = parseSRT(try String(contentsOf: output, encoding: .utf8))
        XCTAssertEqual(cues.filter { ["嗯？\nHuh?", "是吗？\nYes?"].contains($0.text) }.map(\.start),
                       expected.map(\.start))
        XCTAssertEqual(cues.filter { ["嗯？\nHuh?", "是吗？\nYes?"].contains($0.text) }.map(\.end),
                       expected.map(\.end))
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: output)
        let document = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf: sidecar)))
        let replies = document.cues.filter { ["Huh?", "Yes?"].contains($0.original) }
        XCTAssertEqual(replies.map(\.original), expected.map(\.text))
        XCTAssertEqual(replies.map { secondsToSRTTime($0.start) }, expected.map(\.start))
        XCTAssertEqual(replies.map { secondsToSRTTime($0.end) }, expected.map(\.end))
        XCTAssertTrue(replies.allSatisfy { $0.voice == nil })
        XCTAssertEqual(Data(SubtitleExport.srt(document, content: .bilingual).utf8), try Data(contentsOf: output))
        XCTAssertEqual(try Data(contentsOf: source), Data(raw.utf8))
    }

    private func translationRequests(file: String) async throws -> String {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-stranded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent(file)
        try serializeSRT([
            // 0.3 s before "in": too long a pause for the clean-up to join it to this line.
            cue(1, "01,000", "02,600", "The interest governments have in nuclear weapons,"),
            cue(2, "02,924", "03,594", "in"),
            cue(3, "03,815", "06,304", "weapons of mass destruction, right?"),
            cue(4, "06,436", "10,744", "And in locations on this planet.")
        ]).write(to: source, atomically: true, encoding: .utf8)
        let seen = RequestLog()
        let translator = ConfiguredTranslator(
            settings: AppSettings(
                translationEngine: .anthropicCompatible,
                translationBaseURL: "https://example.invalid",
                translationModel: "test-model",
                translationAuthToken: "token",
                smartTranslationPromptsEnabled: false
            ),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, system, userContent, _, _ in
                // Re-segmentation answers nothing usable, so the lines stay as recognised.
                if (system ?? "").contains("待断句文本") {
                    return ModelReply(text: "", reachedOutputLimit: false)
                }
                await seen.add(userContent)
                let reply = userContent.split(separator: "\n").map { line in
                    "\(line.split(separator: "|", maxSplits: 1).first ?? "")|中"
                }.joined(separator: "\n")
                return ModelReply(text: reply, reachedOutputLimit: false)
            }
        )
        _ = try await translator.translate(
            srtFile: source, style: .chineseOnly,
            context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
            control: nil, progress: { _ in })
        return await seen.all() + "\n"
    }
}

private actor RequestLog {
    private var requests: [String] = []
    func add(_ request: String) { requests.append(request) }
    func all() -> String { requests.joined(separator: "\n") }
}
