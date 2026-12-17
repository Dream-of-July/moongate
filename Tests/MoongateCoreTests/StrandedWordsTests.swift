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
