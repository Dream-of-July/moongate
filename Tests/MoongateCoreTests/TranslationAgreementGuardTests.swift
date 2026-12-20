import XCTest
@testable import MoongateCore

final class TranslationAgreementGuardTests: XCTestCase {
    func testOnlyExactPolarityOrReferentContradictionsAndLostContrast() {
        let lost = TranslationAgreementGuard.losesMeaning
        XCTAssertTrue(lost("I don't agree with her.", "我同意她"))
        XCTAssertTrue(lost("I don't agree with her.", "我同意她的看法！"))
        XCTAssertTrue(lost("I agree with him.", "我不同意他"))
        XCTAssertTrue(lost("I agree with you.", "我同意她"))
        XCTAssertTrue(lost("I agree with her.", "我認同他的觀點"))
        XCTAssertTrue(lost("I agree with her, not him.", "我同意她"))
        XCTAssertTrue(lost("I agree with him, not her!", "我贊同他"))
        XCTAssertTrue(lost("I agree with her.", "我赞同她，而不是他"))
        XCTAssertTrue(lost("I agree with him.", "我認同他的觀點，而不是她！"))
        XCTAssertTrue(lost("I agree.", "我同意她，不是他"))
        XCTAssertTrue(lost("I disagree with them.", "我同意你们"))

        XCTAssertFalse(lost("I don’t agree with her.", "我不認同她的意見"))
        XCTAssertFalse(lost("I agree with her, not him.", "我赞同她，而不是他"))
        XCTAssertFalse(lost("I agree with him, not her.", "我認同他的觀點，不認同她！"))
        XCTAssertFalse(lost("I agree with her.", "我同意她的看法"))
        XCTAssertFalse(lost("I agree with her.", "我同意"))
        XCTAssertFalse(lost("I agree.", "我同意她"), "Ordinary contextual referent is not an invented exclusion.")
        XCTAssertFalse(lost("I agree.", "我同意他，不是他"), "An ambiguous contrast is outside this grammar.")
        XCTAssertFalse(lost("I agree with her.", "我赞同她，而不是反对他"), "An open-ended qualification is outside this guard.")
        XCTAssertFalse(lost("I agree with them.", "我同意她"))
        XCTAssertFalse(lost("I agree with you.", "我同意你們"))
        XCTAssertFalse(lost("I agree with her, not him.", "我只赞同她"))
        XCTAssertFalse(lost("I agree, not her.", "我不同意"))
        XCTAssertFalse(lost("I might not agree with her.", "我可能不同意她"))
        XCTAssertFalse(lost("I agree with her.", "我不反对她"))
        XCTAssertFalse(lost("I agree with her.", "我不完全同意她的观点"))
        XCTAssertFalse(lost("I agree with her.", "我不同意她吗？"))
        XCTAssertFalse(lost("I agree with her?", "我不同意她"))
        XCTAssertFalse(lost("“I agree with her.”", "我不同意她"))
        XCTAssertFalse(lost("I agree with her.", "「我不同意她」"))
        XCTAssertFalse(lost("I agree with her.", "- 我不同意她"))
        XCTAssertFalse(lost("I agree with her.", "我不同意她\n我理解她"))
        XCTAssertFalse(lost("I agree with her in principle, but not today.", "我不同意她"))
        XCTAssertFalse(lost("아 네.", "不"))
        XCTAssertTrue(TranslationAgreementGuard.supports(sourceLanguage: "en", targetLanguage: "zh-Hans"))
        XCTAssertFalse(TranslationAgreementGuard.supports(sourceLanguage: "ko", targetLanguage: "zh-Hans"))
        XCTAssertFalse(TranslationAgreementGuard.supports(sourceLanguage: "en", targetLanguage: "ja"))
        XCTAssertFalse(TranslationAgreementGuard.supports(sourceLanguage: nil, targetLanguage: "zh-Hans"))
    }

    func testConfiguredReplyCannotPublishKnownWrongSpeechOrMoveItsOriginalClock() async throws {
        let original = [
            "I don't agree with her.",
            "I do not agree with you.",
            "I agree with her, not him.",
            "I agree with her.",
            "I might not agree with her.",
            "I agree with them.",
            "I agree with her, not him.",
            "I agree with her.",
            "Huh?",
            "I agree with him.",
            "I agree with him."
        ]
        let translated = [
            "我同意她",
            "我不同意你",
            "我同意她",
            "我同意他",
            "我可能不同意她",
            "我同意",
            "我赞同她，而不是他",
            "我赞同她，而不是他",
            "嗯？",
            "我認同他，而不是她",
            "我认同他的观点"
        ]
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-agreement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("conversation.en.srt")
        let cues = original.enumerated().map { index, text in
            let start = index == 8 ? "00:00:36,550" : String(format: "00:00:%02d,000", index * 5 + 1)
            let end: String
            switch index {
            case 0: end = "00:00:01,400"
            case 7: end = "00:00:36,400"
            case 8: end = "00:00:36,950"
            default: end = String(format: "00:00:%02d,000", index * 5 + 3)
            }
            return SubtitleCue(index: index + 1, start: start, end: end, text: text)
        }
        let sourceSRT = serializeSRT(cues)
        let parsed = parseSRT(sourceSRT)
        let prepared = cleanCues(parsed)
        XCTAssertEqual(prepared.map(\.text), cues.map(\.text))
        XCTAssertEqual(prepared.map(\.start), cues.map(\.start))
        XCTAssertEqual(prepared.map(\.end), cues.map(\.end))
        XCTAssertEqual(SubtitleReadabilityPass.unchangedShortReplyPositions(in: prepared, source: parsed), [8])
        try sourceSRT.write(to: source, atomically: true, encoding: .utf8)
        let calls = Requests()
        let reply = translated.enumerated().map { "\($0.offset + 1)|\($0.element)" }.joined(separator: "\n")
        let translator = ConfiguredTranslator(
            settings: GoldenTranslationFixture.settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, _, _, _, _ in
                await calls.record()
                return ModelReply(text: reply, reachedOutputLimit: false)
            }
        )

        let output = try await translator.translate(srtFile: source, style: .bilingual,
            context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
            control: nil, progress: { _ in })
        let count = await calls.count
        XCTAssertEqual(count, 1, "A deterministic original fallback does not request another translation.")
        let writtenCues = parseSRT(try String(contentsOf: output, encoding: .utf8))
        let checked: Set<Int> = [0, 2, 3, 7, 9]
        let expected: [String] = original.indices.map { checked.contains($0) ? original[$0] : translated[$0] + "\n" + original[$0] }
        XCTAssertEqual(writtenCues.map(\.text), expected)
        XCTAssertEqual(writtenCues.map(\.start), cues.map(\.start))
        XCTAssertEqual(writtenCues.map(\.end), cues.map(\.end), "Exact short source and reply windows stay separate.")
        XCTAssertEqual(try XCTUnwrap(writtenCues.dropFirst(7).first).text, original[7],
                       "Do not give this speaker the next clause.")
        let shortReply = try XCTUnwrap(writtenCues.dropFirst(8).first)
        XCTAssertEqual(shortReply.text, "嗯？\nHuh?")
        XCTAssertFalse(shortReply.text.contains("而不是"))
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), sourceSRT)

        let stored = SubtitleDocument.sidecarURL(forTranslatedSubtitle: output)
        let document = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf: stored)))
        XCTAssertEqual(document.cues.map(\.original), original)
        let expectedTranslations: [String?] = translated.indices.map { checked.contains($0) ? nil : translated[$0] }
        XCTAssertEqual(document.cues.map(\.translation), expectedTranslations)
        XCTAssertEqual(Data(SubtitleExport.srt(document, content: .bilingual).utf8), try Data(contentsOf: output))
    }

    func testFallbackWindowIsNotLaidAcrossTheFollowingCue() {
        let source = [
            SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:01,400", text: "I don't agree with her."),
            SubtitleCue(index: 2, start: "00:00:01,450", end: "00:00:03,300", text: "Let's start from the list.")
        ]
        let translated = [
            (text: source[0].text, usedSourceFallback: true),
            (text: "我们从这张表开始", usedSourceFallback: false)
        ]
        let unfixed = SubtitleReadabilityPass.applyTrackingOrigins(cues: source,
            translatedLines: translated, targetLanguage: "zh-Hans", keepsLineStructure: false)
        let fixed = SubtitleReadabilityPass.applyTrackingOrigins(cues: source,
            translatedLines: translated, targetLanguage: "zh-Hans", keepsLineStructure: false, fixedSemanticFallbacks: [0])
        XCTAssertGreaterThan(unfixed.cues[0].end, source[0].end, "The ordinary pass may extend or borrow.")
        XCTAssertEqual(fixed.cues.map(\.start), source.map(\.start))
        XCTAssertEqual(fixed.cues.map(\.end), source.map(\.end))
        XCTAssertEqual(fixed.origins, [[0], [1]])
        XCTAssertTrue(fixed.translatedLines[0].usedSourceFallback)
    }

    private actor Requests {
        private(set) var count = 0
        func record() { count += 1 }
    }
}
