import XCTest
@testable import MoongateCore
import MoongateMobileCore

final class MandarinConditionalResegmentationTests: XCTestCase {
    func testOnlyExactMandarinOrUnspecifiedChineseLanguageTagsAdmitRestoration() {
        let admits = ConfiguredTranslator.admitsMandarinConditionalSourceLanguage
        for tag in ["zh", "zh-Hans", "zh_Hant", "cmn", "zh-CN", "zh-SG", "zh-TW", "zh-HK", "zh-MO"] {
            XCTAssertTrue(admits(tag), tag)
        }
        for tag in ["yue", "yue-HK", "zh-yue", "zh_yue", "ZH-YUE-HK", "zh-nan", "zh-Hans-x-auto", "cmn-x-auto", "ja", ""] {
            XCTAssertFalse(admits(tag), tag)
        }
        XCTAssertFalse(admits(nil))
    }

    func testNumberedInlineTurnMarkersNeverAdmitARecordedContinuation() {
        let markers = [">>", "＞＞", ">＞"]
        let numbered = markers.enumerated().map { i, marker in
            SubtitleCue(index: 31 + (i * 9), start: secondsToSRTTime(Double(i * 4)),
                        end: secondsToSRTTime(Double(i * 4 + 2)),
                        text: "如果明天到了，\(marker) 请下一位发言")
        }
        let parsed = parseSRT(serializeSRT(numbered))
        XCTAssertEqual(parsed.map(\.index), [31, 40, 49])
        let prepared = cleanCues(parsed)
        XCTAssertEqual(prepared.map(\.text), numbered.map(\.text),
                       "An inline turn after punctuation survives normal cleanup.")
        for cue in prepared {
            XCTAssertNil(ConfiguredTranslator.recordedConditionalTail(cue.text, after: "如果"))
        }
        XCTAssertEqual(ConfiguredTranslator.recordedConditionalTail("如果室温>三十度，就打开空调", after: "如果"),
                       "室温>三十度，就打开空调", "A single comparison sign does not indicate a turn.")
    }

    func testNumberedMandarinRecordingRestoresOnlyTheWholeOwnedConditional() async throws {
        let ordinals = Array("甲乙丙丁戊己庚辛壬癸子丑寅卯辰巳午未申酉戌亥乾坤震巽坎離")
        var source = ordinals.map { "第\($0)份记录已经整理完毕" }
        source[2] = "这扇门已经锁好了。"
        source[3] = "如果明天下雨，就改在室内"
        source[9] = "请先听我把行程说完。"
        source[10] = "如果"
        // A different speaker takes the floor here in the synthetic source.
        source[11] = "— 我是下一位讲者，请大家签名。"
        source[23] = "最后一盏灯已经点亮了。"
        source[24] = "假如仓库关闭，我们改从南门进"
        // First cue of the next model chunk: a new sentence, not the preceding condition.
        source[25] = "接下来我负责登记访客"

        let cues = source.enumerated().map { i, text -> SubtitleCue in
            let start = i == 10 ? 32.59 : Double(i * 3)
            let end = i == 10 ? 32.95 : start + 2
            return SubtitleCue(index: 101 + 7 * i, start: secondsToSRTTime(start),
                               end: secondsToSRTTime(end), text: text)
        }
        let raw = serializeSRT(cues)
        let admitted = parseSRT(raw)
        XCTAssertEqual(admitted.map(\.index), cues.map(\.index))
        XCTAssertTrue(ConfiguredTranslator.looksLikeAutoCaption(admitted))
        let cleaned = cleanCues(admitted)
        XCTAssertEqual(cleaned.map(\.start), admitted.map(\.start))
        XCTAssertEqual(cleaned.map(\.end), admitted.map(\.end))
        XCTAssertEqual(cleaned.count, 28)

        var cuts = cleaned.prefix(25).map(\.text)
        cuts.replaceSubrange(24...24, with: ["假如", "仓库关闭，我们改从南门进"])
        cuts.replaceSubrange(3...3, with: ["如果", "明天下雨，就改在室内"])
        let first = Self.reply(cuts)
        let second = Self.reply(cleaned.suffix(3).map(\.text))
        let requests = RequestLog()

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-conditional-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("numbered.local-asr.zh.srt")
        try raw.write(to: input, atomically: true, encoding: .utf8)
        let translator = ConfiguredTranslator(
            settings: AppSettings(
                translationEngine: .anthropicCompatible, translationBaseURL: "https://example.invalid",
                translationModel: "fixture", translationAuthToken: "fixture", smartTranslationPromptsEnabled: false
            ),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: { _, system, userContent, _, _ in
                if system?.contains(ConfiguredTranslator.verbatimSegmentationRule) == true {
                    await requests.record(segmentation: true)
                    let isFirst = userContent.contains("这扇门已经锁好了。")
                    return ModelReply(text: isFirst ? first : second, reachedOutputLimit: false)
                }
                await requests.record(segmentation: false)
                let lines = userContent.split(separator: "\n").compactMap { line -> String? in
                    let fields = line.split(separator: "|", maxSplits: 1)
                    guard fields.count == 2, let number = Int(fields[0]) else { return nil }
                    return "\(number)|Sample line \(number)."
                }.joined(separator: "\n")
                return ModelReply(text: lines, reachedOutputLimit: false)
            }
        )

        let output = try await translator.translate(
            srtFile: input, style: .bilingual,
            context: TranslationContext(sourceLanguage: "zh-Hans", targetLanguage: "en", sourceTimingProfile: "speech"),
            control: nil, progress: { _ in }
        )
        let tally = await requests.counts
        XCTAssertEqual(tally.segmentation, 2, "Use the actual 25-cue model split; no extra operation.")
        XCTAssertEqual(tally.translation, 1)
        let written = parseSRT(try String(contentsOf: output, encoding: .utf8))
        let sidecar = try XCTUnwrap(SubtitleDocument.decode(
            try Data(contentsOf: SubtitleDocument.sidecarURL(forTranslatedSubtitle: output))
        ))
        XCTAssertEqual(written.map(\.start), cues.map(\.start))
        XCTAssertEqual(written.map(\.end), cues.map(\.end), "Neither adjacent speech nor its gap is time to borrow.")
        XCTAssertEqual(sidecar.cues.map(\.original), cleaned.map(\.text))
        for i in [2, 3, 9, 10, 11, 23, 24, 25] {
            let cue = try XCTUnwrap(written.dropFirst(i).first)
            XCTAssertEqual(cue.text, "Sample line \(i + 1).\n" + cleaned[i].text)
            XCTAssertEqual(cue.start, cues[i].start)
            XCTAssertEqual(cue.end, cues[i].end)
        }
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), raw)
    }

    private static func reply(_ lines: [String]) -> String {
        lines.enumerated().map { "\($0.offset + 1)|\($0.element)" }.joined(separator: "\n")
    }

    private actor RequestLog {
        private(set) var counts = (segmentation: 0, translation: 0)

        func record(segmentation: Bool) {
            if segmentation { counts.segmentation += 1 } else { counts.translation += 1 }
        }
    }
}
