@testable import MoongateCore
import XCTest

final class CoreRuntimeLocalizationTests: XCTestCase {
    override func tearDown() {
        CoreL10n.setLanguage(.zhHans)
        super.tearDown()
    }

    func testCoreErrorDescriptionsUseRuntimeLanguage() {
        CoreL10n.setLanguage(.en)
        XCTAssertEqual(
            MoongateError.binaryNotFound("yt-dlp").errorDescription,
            "Cannot find yt-dlp. Install the download components, then try again."
        )
        // ffmpeg is the one binary that still comes from Homebrew; the sentence points at the
        // settings page that installs it, not at a Terminal command.
        XCTAssertEqual(
            MoongateError.binaryNotFound("ffmpeg").errorDescription,
            "Cannot find ffmpeg. You can install it in Settings › Storage & Components."
        )
        // It must not read as the app's own download components, which install yt-dlp and deno.
        for language in ResolvedLanguage.allCases {
            CoreL10n.setLanguage(language)
            let text = MoongateError.binaryNotFound("ffmpeg").errorDescription ?? ""
            XCTAssertNotEqual(LinkFailureClassifier.classify(diagnostic: text), .componentMissing, text)
        }
        CoreL10n.setLanguage(.en)

        CoreL10n.setLanguage(.zhHant)
        XCTAssertEqual(MoongateError.cancelled.errorDescription, "已取消")
        // The sign-in button sits next to it, so the sentence does not describe it.
        XCTAssertEqual(MoongateError.loginRequired("youtube.com").errorDescription, "youtube.com 需要登入才能下載。")
    }

    /// A missing yt-dlp is repaired from the app's own download components, never with
    /// Homebrew, and the sentence stays recognisable as "a component is missing".
    func testMissingDownloaderPointsAtTheDownloadComponentsInEveryLanguage() {
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            CoreL10n.setLanguage(language)
            for name in ["yt-dlp", "deno"] {
                let text = MoongateError.binaryNotFound(name).errorDescription ?? ""
                XCTAssertTrue(text.contains(name), text)
                XCTAssertFalse(text.lowercased().contains("brew"), text)
                XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: text), .componentMissing, text)
            }
        }
        CoreL10n.setLanguage(.zhHans)
        XCTAssertEqual(MoongateError.binaryNotFound("yt-dlp").errorDescription, "找不到 yt-dlp。请安装下载组件后重试。")
    }

    func testCoreReadinessMessagesUseRuntimeLanguage() {
        CoreL10n.setLanguage(.en)
        let english = AppSettings(aiEngine: .appleTranslationLowLatency)
            .translationReadiness(context: TranslationContext(sourceLanguage: nil, targetLanguage: "zh-Hans"))
        XCTAssertEqual(
            english.issues.map(\.message),
            ["Check system translation capability first.", "Download the matching language first."]
        )

        CoreL10n.setLanguage(.zhHant)
        let appleTranslation = AppSettings(aiEngine: .appleTranslationLowLatency)
            .translationReadiness(context: TranslationContext(sourceLanguage: nil, targetLanguage: "zh-Hant"))
        XCTAssertTrue(
            appleTranslation.issues.map(\.message).contains("需要先下載對應語言。")
        )
    }

    func testAppleTranslationExecutorErrorsUseRuntimeLanguage() async throws {
        CoreL10n.setLanguage(.zhHant)
        let executor = DefaultAppleTranslationExecutor()
        let request = AppleTranslationBatchRequest(
            engine: .appleTranslationLowLatency,
            context: TranslationContext(sourceLanguage: nil, targetLanguage: "zh-Hant"),
            segments: [AppleTranslationSegment(number: 1, text: "Hello.")]
        )

        do {
            _ = try await executor.translate(request)
            XCTFail("Expected missing source language to fail before runtime execution.")
        } catch MoongateError.translateFailed(let message) {
            XCTAssertEqual(
                message,
                "系統翻譯要先知道原文語言，選好原文語言後再試一次。"
            )
        }
    }

    func testHardwareAccelerationNoticeUsesRuntimeLanguage() {
        CoreL10n.setLanguage(.en)
        XCTAssertEqual(
            PipelineAccelerationReport.compatibilityModeNotice,
            "Compatibility mode is in use, so processing may take longer than estimated."
        )

        CoreL10n.setLanguage(.zhHant)
        XCTAssertEqual(
            PipelineAccelerationReport.compatibilityModeNotice,
            "遇到相容性問題，實際耗時可能比預估更久。"
        )
    }
}
