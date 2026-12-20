import XCTest
@testable import MoongateCore

final class GeneratedVoiceHintTests: XCTestCase {
    func testOnlyUnambiguousEchoOfExactNumericHintCanBeRemoved() {
        let strip = ConfiguredTranslator.spokenTextWithoutEchoedVoiceHint
        XCTAssertEqual(strip("Speaker 0: 我不同意她的说法", 0, "I do not agree with her."),
                       "我不同意她的说法")
        XCTAssertEqual(strip("說話人1：她沒有叫他離開", 1, "She did not ask him to leave."),
                       "她沒有叫他離開")
        XCTAssertEqual(strip("Voice group 0:", 0, "We can check this again."), "")
        XCTAssertEqual(strip("Speaker 0: 我不会跟他走", 0, "I won't leave with him."), "我不会跟他走")

        XCTAssertNil(strip("Speaker 1: 他没有离开", 0, "He did not leave."))
        XCTAssertNil(strip("Speaker 01: 他没有离开", 1, "He did not leave."))
        XCTAssertNil(strip("Speaker 4: 他没有离开", 4, "He did not leave."))
        XCTAssertNil(strip("「Speaker 1: 原样」", 1, "Keep this as stated."))
        XCTAssertNil(strip("- Speaker 1: 原样", 1, "Keep this as stated."))
        XCTAssertNil(strip("Alice: 我没有说过", 1, "I never said it."))
        XCTAssertNil(strip("Speaker 1: Speaker 0: 没说过", 1, "I never said it."))
        XCTAssertNil(strip("Speaker 1: +12", 1, "That is a measurement."))
        XCTAssertNil(strip("Speaker 1: 「我不会离开」", 1, "I will not leave."))
        XCTAssertNil(strip("Speaker 1: 内部对白", 1, "Speaker 1: This was in the script."))
        XCTAssertNil(strip("Speaker 1: 逐字保留", 1, "Keep the words “I never left”."))
        XCTAssertNil(strip("Speaker 1: 逐字保留", 1, "Keep the words 'I never left'."))
        XCTAssertNil(strip("Voice group 1: 数字变量", 1, "print(speaker_1)"))
        XCTAssertNil(strip("Speaker 1: 这个人", 1, "Speaker One did not agree."))
        XCTAssertNil(strip("说话人1：他说了原句", 1, "話者がそのまま読み上げた。"))
    }

    #if os(macOS)
    func testConfiguredTranslationRemovesHintBeforeRawSRTAndSidecarWithoutAnotherRequest() async throws {
        let originals = [
            "I do not agree with her.",
            "She did not ask him to leave.",
            "We can check this again.",
            "Keep the words exactly as written.",
            "Nobody gave me a role."
        ]
        let reply = """
        1|Speaker 0: 我不同意她的说法
        2|說話人1：她沒有叫他離開
        3|Voice group 0:
        4|「Speaker 1: 逐字引用」
        5|Speaker 0: 没人给我分角色
        """
        let result = try await run(originals: originals, voices: [0, 1, 0, 1]) { _, _ in reply }

        XCTAssertEqual(result.requests.count, 1)
        XCTAssertTrue(result.requests.first?.hasPrefix(
            "Voice groups by line for pronouns and tone only. Never print group labels. 1=0, 2=1, 3=0, 4=1\n"
        ) == true)
        XCTAssertEqual(result.rawCues.map(\.text), [
            "我不同意她的说法\n" + originals[0],
            "她沒有叫他離開\n" + originals[1],
            originals[2],
            "「Speaker 1: 逐字引用」\n" + originals[3],
            "Speaker 0: 没人给我分角色\n" + originals[4]
        ])
        XCTAssertEqual(result.document.cues.map(\.original), originals)
        XCTAssertEqual(result.document.cues.map(\.translation), [
            "我不同意她的说法", "她沒有叫他離開", nil, "「Speaker 1: 逐字引用」", "Speaker 0: 没人给我分角色"
        ])
        XCTAssertEqual(result.document.cues.map(\.voice), [nil, nil, nil, nil, nil],
                       "The translator cannot infer voices from reply text.")
    }

    func testExistingRepairWithoutHintCannotAuthorizeDeletion() async throws {
        let originals = ["I won't leave with him.", "She did not leave."]
        let result = try await run(originals: originals, voices: [0, 1]) { count, _ in
            count == 1 ? "1|Voice group 0: 我不会跟他走" : "2|Speaker 1: 她没有离开"
        }
        XCTAssertEqual(result.requests.count, 2, "only the existing missing-line repair")
        XCTAssertTrue(result.requests.first?.contains("1=0, 2=1") == true)
        XCTAssertEqual(result.requests.last, "2|She did not leave.")
        // The first result had an exact hint; the correction request did not.
        XCTAssertEqual(result.rawCues.map(\.text), [
            "我不会跟他走\n" + originals[0],
            "Speaker 1: 她没有离开\n" + originals[1]
        ])
    }

    private actor Requests {
        private var sent: [String] = []
        func record(_ prompt: String) -> Int {
            sent.append(prompt)
            return sent.count
        }
        func snapshot() -> [String] { sent }
    }

    private func run(
        originals: [String], voices: [Int], reply: @escaping @Sendable (Int, String) -> String
    ) async throws -> (rawCues: [SubtitleCue], document: SubtitleDocument, requests: [String]) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-voice-hint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("speech.en.srt")
        let cues = originals.enumerated().map { index, original in
            SubtitleCue(index: index + 1,
                start: String(format: "00:00:%02d,000", index * 4 + 1),
                end: String(format: "00:00:%02d,000", index * 4 + 3), text: original)
        }
        let raw = serializeSRT(cues)
        try raw.write(to: source, atomically: true, encoding: .utf8)
        let turns = voices.enumerated().map { index, voice in
            Conversation.Turn(start: Double(index * 4 + 1), end: Double(index * 4 + 3), voice: voice)
        }
        let requests = Requests()
        let translator = ConfiguredTranslator(
            settings: GoldenTranslationFixture.settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, _, userContent, _, _ in
                let count = await requests.record(userContent)
                return ModelReply(text: reply(count, userContent), reachedOutputLimit: false)
            }
        )
        let output = try await Conversation.$current.withValue(turns) {
            try await translator.translate(srtFile: source, style: .bilingual,
                context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
                control: nil, progress: { _ in })
        }
        let outputCues = parseSRT(try String(contentsOf: output, encoding: .utf8))
        XCTAssertEqual(outputCues.map(\.start), cues.map(\.start))
        XCTAssertEqual(outputCues.map(\.end), cues.map(\.end))
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), raw)
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: output)
        let document = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf: sidecar)))
        return (outputCues, document, await requests.snapshot())
    }
    #endif
}
