import MoongateRemoteCore
import XCTest

final class WordingTests: XCTestCase {
    func testPaidSummaryNamesTheServiceAndTheSteps() {
        XCTAssertEqual(RemoteWording.paidSummary(steps: [.translation, .glosses], service: "DeepSeek"), "DeepSeek：翻译字幕、生词注释")
        XCTAssertEqual(RemoteWording.paidSummary(steps: [.cloudRecognition], service: nil), "云端识别语音")
        XCTAssertEqual(RemoteWording.paidSummary(steps: [], service: "DeepSeek"), "DeepSeek")
    }

    func testStatusWordsMatchTheSharedSpec() {
        XCTAssertEqual(RemoteWording.status(.downloading), "下载中")
        XCTAssertEqual(RemoteWording.status(.recognizing), "识别中")
        XCTAssertEqual(RemoteWording.status(.translating), "翻译中")
        XCTAssertEqual(RemoteWording.status(.queued), "排队中")
        // Getting ready (link, speech model, tools) reads as downloading,
        // with its share like the bar under it.
        XCTAssertEqual(RemoteWording.status(.preparing), "下载中")
        XCTAssertEqual(RemoteWording.status(.preparing, progress: 0.35), "下载中 35%")
        XCTAssertEqual(RemoteWording.status(.needsAttention), "需要处理")
        // Every stage has words.
        for stage in RemoteStage.allCases { XCTAssertFalse(RemoteWording.status(stage).isEmpty) }
    }

    func testPercentOnlyWhileMoving() {
        XCTAssertEqual(RemoteWording.status(.downloading, progress: 0.456), "下载中 45%")
        XCTAssertEqual(RemoteWording.status(.downloading, progress: 1.2), "下载中 100%")
        XCTAssertEqual(RemoteWording.status(.paused, progress: 0.4), "已暂停")
        XCTAssertEqual(RemoteWording.status(.translating, progress: nil), "翻译中")
    }

    func testDurations() {
        XCTAssertEqual(RemoteWording.duration(178), "3 分钟")
        XCTAssertEqual(RemoteWording.duration(4100), "1 小时 8 分钟")
        XCTAssertEqual(RemoteWording.duration(3600), "1 小时")
        XCTAssertEqual(RemoteWording.duration(42), "42 秒")
        XCTAssertNil(RemoteWording.duration(nil))
        XCTAssertNil(RemoteWording.duration(.nan))
        XCTAssertEqual(RemoteWording.remaining(30), "剩不到 1 分钟")
        XCTAssertEqual(RemoteWording.remaining(61), "剩 2 分钟")
        XCTAssertEqual(RemoteWording.remaining(3600), "剩 1 小时")
        XCTAssertEqual(RemoteWording.remaining(3900), "剩 1 小时 5 分钟")
        XCTAssertNil(RemoteWording.remaining(0))
    }

    func testInfoLine() {
        let zh = [RemoteSubtitleTrack(originalLanguage: "ja", targetLanguage: "zh-Hans")]
        XCTAssertEqual(RemoteWording.infoLine(site: "YouTube", duration: 178, subtitles: zh), "YouTube · 3 分钟 · 中文字幕")
        let ja = [RemoteSubtitleTrack(originalLanguage: "ja", targetLanguage: nil)]
        XCTAssertEqual(RemoteWording.infoLine(site: nil, duration: nil, subtitles: ja), "日语字幕")
        XCTAssertEqual(RemoteWording.infoLine(site: "Bilibili", duration: nil, subtitles: []), "Bilibili")
    }

    func testModeNamesAndOrder() {
        XCTAssertEqual(RemoteWording.modeOrder.map(RemoteWording.modeName), ["原文", "译文", "双语", "关闭"])
    }
}

final class WordingLanguageTests: XCTestCase {
    func testModeNamesUseLanguages() {
        XCTAssertEqual(RemoteWording.modeName(.original, original: "ja", translation: "zh-Hans"), "日语")
        XCTAssertEqual(RemoteWording.modeName(.translation, original: "ja", translation: "zh-Hans"), "中文")
        XCTAssertEqual(RemoteWording.modeName(.original, original: nil, translation: nil), "原文")
        XCTAssertEqual(RemoteWording.modeName(.bilingual, original: "ja", translation: "zh"), "双语")
        // Only one side known: that side still gets its language.
        XCTAssertEqual(RemoteWording.modeName(.original, original: "ja", translation: nil), "日语")
    }

    func testChineseToChineseKeepsTheTwoModesApart() {
        XCTAssertEqual(RemoteWording.modeName(.original, original: "zh-Hans", translation: "zh-Hant"), "原文")
        XCTAssertEqual(RemoteWording.modeName(.translation, original: "zh-Hans", translation: "zh-Hant"), "译文")
        XCTAssertEqual(RemoteWording.modeName(.original, original: "zh", translation: "zh-Hant"), "原文")
    }

    func testResolutionNames() {
        XCTAssertEqual(RemoteWording.resolutionName("2160p"), "4K")
        XCTAssertEqual(RemoteWording.resolutionName("best"), "最高画质")
    }
}
