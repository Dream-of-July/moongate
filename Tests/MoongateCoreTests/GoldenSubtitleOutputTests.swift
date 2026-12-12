import XCTest
@testable import MoongateCore

/// Byte-for-byte pins for the two subtitle outputs users already rely on:
/// the translated SRT written by `ConfiguredTranslator.translate` and the burned ASS
/// produced by `FFmpegBurner.makeASS`. The fixtures in `Tests/fixtures/golden-subtitles`
/// were captured from the code BEFORE the M3 subtitle-document / layout refactor
/// (commit 19e7b08) and must never be regenerated to make a test pass.
///
/// Deliberate regeneration, 2026-12-12: the owner asked for subtitles that stay on
/// screen long enough to read, so `translate` now ends with `SubtitleReadabilityPass`.
/// The three `translate-*.srt` fixtures were regenerated once from the new output after
/// checking every difference against the pass rules. Only three end times moved, the
/// same in all three files; no text, start time or cue count changed:
///   cue 5 "NASA"                       end 13,000 -> 13,150 (0.75 s -> the 0.9 s minimum, into its 0.5 s gap)
///   cue 6 "See you next time, friends." end 15,000 -> 15,120 (needs 2.0 s; stops 0.08 s before cue 7)
///   cue 7 "Ignition sequence start."    end 16,000 -> 16,200 (source-only, 21 letters need 1.0 s; last cue)
/// The `ass-*.ass` fixtures were not touched.
final class GoldenSubtitleOutputTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-golden-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: Translated SRT

    func testTranslatedSRTBytesMatchPreRefactorGolden() async throws {
        let cases: [(SubtitleStyle, String, String)] = [
            (.bilingual, "zh-Hans", "translate-bilingual.zh-Hans.srt"),
            (.chineseOnly, "zh-Hans", "translate-chineseonly.zh-Hans.srt"),
            (.bilingual, "zh-TW", "translate-bilingual.zh-Hant.srt"),
        ]
        for (style, target, goldenName) in cases {
            let dir = tempDir.appendingPathComponent(goldenName, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let source = dir.appendingPathComponent("Talk [abc123].en.srt")
            try GoldenTranslationFixture.sourceSRT.write(to: source, atomically: true, encoding: .utf8)
            let translator = ConfiguredTranslator(
                settings: GoldenTranslationFixture.settings(),
                appleTranslationExecutor: DefaultAppleTranslationExecutor(),
                modelSender: GoldenTranslationFixture.sender
            )
            let output = try await translator.translate(
                srtFile: source,
                style: style,
                context: TranslationContext(sourceLanguage: "en", targetLanguage: target),
                control: nil,
                progress: { _ in }
            )
            let actual = try Data(contentsOf: output)
            let expected = try Self.golden(goldenName)
            XCTAssertEqual(actual, expected, "translated SRT bytes changed for \(goldenName)")
        }
    }

    // MARK: Burned ASS

    func testBurnedASSBytesMatchPreRefactorGolden() throws {
        for fixture in GoldenASSFixture.cases {
            let ass = FFmpegBurner.makeASS(
                cues: GoldenASSFixture.cues,
                aspect: fixture.aspect,
                fontScale: fixture.scale,
                alignment: fixture.alignment,
                primaryColorBGRHex: fixture.color
            )
            XCTAssertEqual(Data(ass.utf8), try Self.golden("ass-\(fixture.name).ass"), "burned ASS changed for \(fixture.name)")
        }
        let chineseOnly = [
            SubtitleCue(index: 1, start: "00:00:01,000", end: "00:00:02,000", text: "仅中文第一句"),
            SubtitleCue(index: 2, start: "00:00:02,500", end: "00:00:04,000", text: "仅中文第二句，稍微长一点点"),
        ]
        XCTAssertEqual(Data(FFmpegBurner.makeASS(cues: chineseOnly).utf8), try Self.golden("ass-chineseonly.ass"))
    }

    static func golden(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/fixtures/golden-subtitles")
            .appendingPathComponent(name)
        return try Data(contentsOf: url)
    }
}

enum GoldenASSFixture {
    struct Case {
        let name: String
        let aspect: Double
        let scale: Double
        let alignment: Int
        let color: String
    }

    static func cue(_ index: Int, _ start: String, _ end: String, _ text: String) -> SubtitleCue {
        SubtitleCue(index: index, start: start, end: end, text: text)
    }

    static let cues: [SubtitleCue] = [
        cue(1, "00:00:01,000", "00:00:03,200", "你好，世界\nHello, world"),
        cue(2, "00:00:03,500", "00:00:07,250", "这是一个非常非常长的中文译文句子，用来测试在不同画面比例下的自动换行是否保持不变，以及标点处的切分。\nThis is a very long English original sentence that should wrap across multiple lines when the frame is narrow enough."),
        cue(3, "00:00:08,000", "00:00:09,000", "只有译文"),
        cue(4, "00:00:09,100", "00:00:10,900", "Original only line without any translation at all"),
        cue(5, "00:00:11,000", "00:00:12,000", "我们去吧\n行こうよ、みんなで一緒に"),
        cue(6, "00:00:12,500", "00:00:13,500", "括号{测试}\\反斜杠\nBraces {x} and \\ slash"),
        cue(7, "00:00:14,000", "00:00:15,000", "안녕하세요 여러분 오늘은"),
        cue(8, "01:02:03.4", "01:02:05,067", "时间格式\nTime format"),
        cue(9, "bad", "00:00:20,000", "跳过\nskip"),
        cue(10, "00:00:21,000", "00:00:22,000", "   \n  "),
        cue(11, "00:00:23,000", "00:00:25,000", "Fragmented source\nline that continues\nhere"),
    ]

    static let cases: [Case] = [
        Case(name: "landscape", aspect: 16.0 / 9.0, scale: 1.0, alignment: 2, color: "FFFFFF"),
        Case(name: "portrait", aspect: 9.0 / 16.0, scale: 1.0, alignment: 2, color: "FFFFFF"),
        Case(name: "top-yellow", aspect: 16.0 / 9.0, scale: 1.0, alignment: 8, color: "00FFFF"),
        Case(name: "scale08", aspect: 16.0 / 9.0, scale: 0.8, alignment: 2, color: "FFFFFF"),
        Case(name: "scale14", aspect: 16.0 / 9.0, scale: 1.4, alignment: 2, color: "FFFFFF"),
        Case(name: "portrait-scale14", aspect: 9.0 / 16.0, scale: 1.4, alignment: 8, color: "FFFFFF"),
        Case(name: "square-scale08", aspect: 1.0, scale: 0.8, alignment: 2, color: "FFFFFF"),
        Case(name: "ultrawide", aspect: 3.5, scale: 1.0, alignment: 2, color: "FFFFFF"),
        Case(name: "invalid-aspect", aspect: .nan, scale: 0, alignment: 2, color: "FFFFFF"),
    ]
}

/// A real-looking English source (BOM + CRLF, a sound tag, a two-line cue, an acronym the
/// model leaves untranslated, a cue the model drops, and a cue whose translation sanitises
/// to nothing so the translator keeps the original only).
enum GoldenTranslationFixture {
    static let sourceSRT = "\u{FEFF}1\r\n00:00:01,000 --> 00:00:03,500\r\nWelcome back to the channel.\r\n\r\n2\r\n00:00:04,000 --> 00:00:06,200\r\nToday we are building a tiny robot.\r\n\r\n3\r\n00:00:06,500 --> 00:00:08,000\r\n[music]\r\nOkay!\r\n\r\n4\r\n00:00:08,400 --> 00:00:11,900\r\nIt runs on a single battery,\r\nand it can walk.\r\n\r\n5\r\n00:00:12,000 --> 00:00:13,000\r\nNASA\r\n\r\n6\r\n00:00:13,500 --> 00:00:15,000\r\nSee you next time, friends.\r\n\r\n7\r\n00:00:15,200 --> 00:00:16,000\r\nIgnition sequence start.\r\n"

    static func settings() -> AppSettings {
        AppSettings(
            translationEngine: .anthropicCompatible,
            translationBaseURL: "https://example.invalid",
            translationModel: "test-model",
            translationAuthToken: "token",
            smartTranslationPromptsEnabled: false
        )
    }

    static let translations: [String: String] = [
        "Welcome back to the channel.": "欢迎回到频道。",
        "Today we are building a tiny robot.": "今天我们来做一个小机器人。",
        "Okay!": "好的！",
        "Ignition sequence start.": "。",
        "It runs on a single battery, and it can walk.": "它只用一节电池，还能走路。",
    ]

    static let sender: ConfiguredModelSender = { (_: AppSettings, _: String?, userContent: String, _: Int, _: TranslationContext) async throws -> ModelReply in
        let lines = userContent.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let parts = line.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return String(line) }
            let translated: String = translations[parts[1]] ?? ""
            return "\(parts[0])|\(translated)"
        }
        if !userContent.contains("\n"), lines.first?.hasSuffix("|") == true {
            return ModelReply(text: "", reachedOutputLimit: false)
        }
        return ModelReply(text: lines.joined(separator: "\n"), reachedOutputLimit: false)
    }
}
