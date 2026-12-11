import XCTest
import MoongateMobileCore
@testable import MoongateCore

/// 下载器过旧时 yt-dlp 解不开 YouTube 的播放器校验，只拿到缩略图，最后一行报的是
/// "Requested format is not available"。这类失败必须被认成「组件过旧」并引到更新组件，
/// 不能被说成「临时风控、请重新登录」。样本取自 yt-dlp 2026.06.09 的真实输出。
final class OutdatedDownloaderFailureTests: XCTestCase {

    private static let outdatedStderr = """
    WARNING: Your yt-dlp version (2026.06.09) is older than 90 days!
    WARNING: [youtube] [jsc] Error solving n challenge request using "deno" provider: Error running deno process (returncode: 1): error: Uncaught (in promise) TypeError: a.addOnDisposeCallback is not a function
    WARNING: [youtube] abc123: n challenge solving failed: Some formats may be missing. Ensure you have a supported JavaScript runtime and challenge solver script distribution installed. Review any warnings presented before this message.
    WARNING: Only images are available for download. use --list-formats to see them
    ERROR: [youtube] abc123: Requested format is not available. Use --list-formats for a list of available formats
    """

    private static let bareFormatStderr =
        "ERROR: [youtube] abc123: Requested format is not available. Use --list-formats for a list of available formats"

    private static let missingRuntimeStderr = """
    WARNING: [youtube] No supported JavaScript runtime could be found. Only deno is enabled by default.
    WARNING: [youtube] abc123: n challenge solving failed: Some formats may be missing.
    WARNING: Only images are available for download. use --list-formats to see them
    ERROR: [youtube] abc123: Requested format is not available. Use --list-formats for a list of available formats
    """

    private var savedLanguage: ResolvedLanguage!

    override func setUp() {
        super.setUp()
        savedLanguage = CoreL10n.language
    }

    override func tearDown() {
        CoreL10n.setLanguage(savedLanguage)
        super.tearDown()
    }

    func testAnalyzeFailureFromOutdatedDownloaderIsClassifiedAsOutdatedInEveryLanguage() {
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            CoreL10n.setLanguage(language)
            let message = YtDlpEngine._testFriendlyAnalyzeMessage(Self.outdatedStderr)
            XCTAssertEqual(
                LinkFailureClassifier.classify(diagnostic: message), .componentOutdated,
                "\(language): \(message)"
            )
            XCTAssertFalse(message.contains("风控") || message.contains("風控") || message.contains("risk control"), message)
            XCTAssertFalse(message.contains("Requested format"), "原始报错不该直接露给用户：\(message)")
        }
    }

    func testOnlyImagesAvailableAloneCountsAsOutdated() {
        CoreL10n.setLanguage(.zhHans)
        let stderr = """
        WARNING: Only images are available for download. use --list-formats to see them
        ERROR: [youtube] abc123: Requested format is not available. Use --list-formats for a list of available formats
        """
        let message = YtDlpEngine._testFriendlyAnalyzeMessage(stderr)
        XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: message), .componentOutdated, message)
    }

    func testBareFormatFailureKeepsTheTemporaryRestrictionMessage() {
        CoreL10n.setLanguage(.zhHans)
        let message = YtDlpEngine._testFriendlyAnalyzeMessage(Self.bareFormatStderr)
        XCTAssertTrue(message.contains("风控"), message)
        XCTAssertNotEqual(LinkFailureClassifier.classify(diagnostic: message), .componentOutdated, message)
    }

    func testMissingScriptRuntimeIsNotReportedAsOutdated() {
        CoreL10n.setLanguage(.zhHans)
        let message = YtDlpEngine._testFriendlyAnalyzeMessage(Self.missingRuntimeStderr, denoInstalled: false)
        XCTAssertNotEqual(
            LinkFailureClassifier.classify(diagnostic: message), .componentOutdated,
            "缺脚本运行时要走「安装组件」，不是「更新组件」：\(message)"
        )
    }

    func testDownloadFailureFromOutdatedDownloaderIsClassifiedAsOutdated() {
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            CoreL10n.setLanguage(language)
            let reason = YtDlpEngine._testFriendlyDownloadReason(stderrTail: Self.outdatedStderr)
            XCTAssertEqual(
                LinkFailureClassifier.classify(diagnostic: reason), .componentOutdated,
                "\(language): \(reason)"
            )
        }
    }

    func testRawOnlyImagesWarningIsClassifiedAsOutdated() {
        XCTAssertEqual(
            LinkFailureClassifier.classify(
                diagnostic: "WARNING: Only images are available for download. use --list-formats to see them"
            ),
            .componentOutdated
        )
    }
}
