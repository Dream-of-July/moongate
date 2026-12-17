@testable import MoongateCore
import MoongateMobileCore
import XCTest

/// The translator's side of names, pacing and line timing: what the prompts say and how a
/// resegmentation that half fails is kept.
final class TranslationPacingPromptTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("translation-pacing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func settings() -> AppSettings {
        AppSettings(
            translationEngine: .anthropicCompatible,
            translationBaseURL: "https://example.invalid",
            translationModel: "test-model",
            translationAuthToken: "token",
            smartTranslationPromptsEnabled: false
        )
    }

    /// Replies to a numbered translation request line for line with `map` applied.
    private static func reply(to userContent: String, _ map: (String) -> String) -> String {
        userContent.split(separator: "\n").compactMap { line -> String? in
            let parts = line.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, Int(parts[0]) != nil else { return nil }
            return "\(parts[0])|\(map(String(parts[1])))"
        }.joined(separator: "\n")
    }

    // MARK: - Resegmentation

    func testAlignedChunksAreKeptWhenAnotherChunkFails() async throws {
        // 30 unpunctuated fragments: the first 25 are one request, the last 5 another.
        let cues = (0..<30).map { i in
            SubtitleCue(index: i + 1, start: secondsToSRTTime(Double(i)), end: secondsToSRTTime(Double(i) + 0.9),
                        text: "word\(i)")
        }
        let firstHalf = (0..<13).map { "word\($0)" }.joined(separator: " ")
        let secondHalf = (13..<25).map { "word\($0)" }.joined(separator: " ")
        let translator = ConfiguredTranslator(
            settings: settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, system, userContent, _, _ in
                XCTAssertTrue((system ?? "").contains(ConfiguredTranslator.verbatimSegmentationRule))
                if userContent.contains("word0 ") {
                    return ModelReply(text: "1|\(firstHalf).\n2|\(secondHalf).", reachedOutputLimit: false)
                }
                // The model "corrected" a word: this chunk cannot be aligned.
                return ModelReply(text: "1|word25 word26 world27 word28 word29.", reachedOutputLimit: false)
            }
        )
        let output = try await translator.resegmentForReadability(
            cues, context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"))

        // The first chunk is rebuilt from the model's sentences (long ones split again for
        // reading); the second keeps its fragments and their times.
        let rebuilt = Array(output.dropLast(5))
        let kept = Array(output.suffix(5))
        XCTAssertEqual(rebuilt.map(\.text).joined(separator: " "), firstHalf + ". " + secondHalf + ".")
        XCTAssertLessThan(rebuilt.count, 25)
        XCTAssertEqual(rebuilt.first?.start, cues[0].start)
        XCTAssertEqual(rebuilt.last?.end, cues[24].end)
        XCTAssertEqual(kept.map(\.text), (25..<30).map { "word\($0)" })
        XCTAssertEqual(kept.map(\.start), Array(cues[25...]).map(\.start))
        XCTAssertEqual(kept.map(\.end), Array(cues[25...]).map(\.end))
        XCTAssertEqual(output.map(\.index), Array(1...output.count))
    }

    func testEveryChunkFailingReturnsTheInput() async throws {
        let cues = (0..<30).map { i in
            SubtitleCue(index: i + 1, start: secondsToSRTTime(Double(i)), end: secondsToSRTTime(Double(i) + 0.9),
                        text: "word\(i)")
        }
        let translator = ConfiguredTranslator(
            settings: settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, _, _, _, _ in ModelReply(text: "1|something else entirely.", reachedOutputLimit: false) }
        )
        let output = try await translator.resegmentForReadability(
            cues, context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"))
        XCTAssertEqual(output.map(\.text), cues.map(\.text))
        XCTAssertEqual(output.map(\.start), cues.map(\.start))
        XCTAssertEqual(output.map(\.end), cues.map(\.end))
    }

    // MARK: - Translation prompt

    func testEachLineSaysOnlyWhatIsSaidDuringIt() {
        let prompt = ConfiguredTranslator.systemPrompt(targetLanguageDisplayName: "简体中文", sourceLanguageCode: "ja")
        XCTAssertTrue(prompt.contains("5) 每行字幕只在说到这一行原文时显示"))
        XCTAssertTrue(prompt.contains("宁可把前一行的内容挪到后一行，也不要把后一行的内容挪到前一行"))
        XCTAssertFalse(prompt.contains("视频信息"), "no notes, no extra sections")
    }

    func testNotesCarryVideoInfoNamesPausesAndNeighbours() throws {
        let cues = [
            SubtitleCue(index: 1, start: "00:00:00,000", end: "00:00:01,000", text: "前の行"),
            SubtitleCue(index: 2, start: "00:00:01,100", end: "00:00:02,000", text: "夜遊びの"),
            SubtitleCue(index: 3, start: "00:00:02,100", end: "00:00:03,000", text: "新曲です"),
            SubtitleCue(index: 4, start: "00:00:03,800", end: "00:00:05,000", text: "次は"),
            SubtitleCue(index: 5, start: "00:00:05,100", end: "00:00:06,000", text: "後の行"),
        ]
        let names = SubtitleNameSpelling.names(title: "YOASOBIの曲の作り方", channel: nil, description: nil)
        let yoasobi = try XCTUnwrap(names.first { $0.spelling == "YOASOBI" })
        let notes = TranslationPromptNotes.forChunk(
            1..<4, of: cues,
            videoTitle: "YOASOBIの曲の作り方\n徹底解説",
            videoChannel: "  ",
            names: [SubtitleNameSpelling.Variants(name: yoasobi, spellings: ["夜遊び"])]
        )
        XCTAssertEqual(notes.pausedNumbers, [4])
        XCTAssertEqual(notes.precedingLines, ["前の行"])
        XCTAssertEqual(notes.followingLines, ["後の行"])
        XCTAssertNil(notes.videoChannel)

        let prompt = ConfiguredTranslator.systemPrompt(
            targetLanguageDisplayName: "简体中文", sourceLanguageCode: "ja", notes: notes)
        XCTAssertTrue(prompt.contains("标题：YOASOBIの曲の作り方 徹底解説"))
        XCTAssertFalse(prompt.contains("频道："))
        XCTAssertTrue(prompt.contains("- YOASOBI（识别稿里也写成：夜遊び）"))
        XCTAssertTrue(prompt.contains("编号 4 的前面有明显停顿"))
        XCTAssertTrue(prompt.contains("前文（上一段最后几行，只供理解，不要翻译、不要输出）：\n前の行"))
        XCTAssertTrue(prompt.contains("后文（下一段开头几行，只供理解，不要翻译、不要输出）：\n後の行"))
    }

    func testEnglishTranscriptKeepsItsWordsAndGetsNoNameList() async throws {
        let source = tempDir.appendingPathComponent("podcast.en.srt")
        let lines = [
            "it may be true that we never really know",
            "here is how to cook it at home tonight",
            "we do this every day of the week anyway",
        ]
        try serializeSRT(lines.enumerated().map { index, text in
            SubtitleCue(index: index + 1, start: secondsToSRTTime(Double(index) * 4 + 1),
                        end: secondsToSRTTime(Double(index) * 4 + 4), text: text)
        }).write(to: source, atomically: true, encoding: .utf8)
        let seen = SystemPrompts()
        let translator = ConfiguredTranslator(
            settings: settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, system, userContent, _, _ in
                await seen.add(system ?? "", userContent)
                return ModelReply(text: Self.reply(to: userContent) { _ in "译文" }, reachedOutputLimit: false)
            }
        )
        let output = try await translator.translate(
            srtFile: source, style: .bilingual,
            context: TranslationContext(sourceLanguage: nil, targetLanguage: "zh-Hans",
                                        videoTitle: "Maybe HOW TO Cook Everyday",
                                        videoChannel: "Into The Kitchen",
                                        videoDescription: "NEW VIDEO EVERY WEEK. Anyone can cook."),
            control: nil, progress: { _ in })

        let document = try XCTUnwrap(
            (try? Data(contentsOf: SubtitleDocument.sidecarURL(forTranslatedSubtitle: output))).flatMap(SubtitleDocument.decode))
        XCTAssertEqual(document.cues.map(\.original), lines)
        let requests = await seen.all
        let translation = try XCTUnwrap(requests.first { $0.user.contains("|it may be true") })
        XCTAssertFalse(translation.system.contains("名字的写法以视频信息为准"), translation.system)
        XCTAssertTrue(translation.system.contains("标题：Maybe HOW TO Cook Everyday"))
        XCTAssertTrue(translation.user.contains("|here is how to cook it at home tonight"))
    }

    #if canImport(Darwin)
    func testTitleNameIsSpelledTheSameInOriginalAndTranslation() async throws {
        let source = tempDir.appendingPathComponent("talk.ja.srt")
        try serializeSRT([
            SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:04,000", text: "夜遊びの新曲を作りました。"),
            SubtitleCue(index: 2, start: "00:00:05,000", end: "00:00:08,000", text: "今日はその作り方です。"),
        ]).write(to: source, atomically: true, encoding: .utf8)
        let seen = SystemPrompts()
        let translator = ConfiguredTranslator(
            settings: settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, system, userContent, _, _ in
                await seen.add(system ?? "", userContent)
                return ModelReply(text: Self.reply(to: userContent) { line in
                    line.hasPrefix("YOASOBI") ? "我们做了《夜遊び》的新歌。" : "今天讲讲它是怎么做的。"
                }, reachedOutputLimit: false)
            }
        )
        let output = try await translator.translate(
            srtFile: source, style: .bilingual,
            context: TranslationContext(sourceLanguage: "ja", targetLanguage: "zh-Hans",
                                        videoTitle: "YOASOBIの曲の作り方 徹底解説"),
            control: nil, progress: { _ in })

        let cues = parseSRT(try String(contentsOf: output, encoding: .utf8))
        XCTAssertEqual(cues.first?.text, "我们做了《YOASOBI》的新歌\nYOASOBIの新曲を作りました。")
        let requests = await seen.all
        XCTAssertTrue(requests.contains { $0.user.contains("|YOASOBIの新曲を作りました。") }, "\(requests)")
        XCTAssertTrue(requests.contains { $0.system.contains("标题：YOASOBIの曲の作り方 徹底解説") })
        let document = try XCTUnwrap(
            (try? Data(contentsOf: SubtitleDocument.sidecarURL(forTranslatedSubtitle: output))).flatMap(SubtitleDocument.decode))
        XCTAssertEqual(document.cues.first?.original, "YOASOBIの新曲を作りました。")
        XCTAssertEqual(document.cues.first?.translation, "我们做了《YOASOBI》的新歌")
    }
    #endif
}

private actor SystemPrompts {
    private(set) var all: [(system: String, user: String)] = []
    func add(_ system: String, _ user: String) { all.append((system, user)) }
}
