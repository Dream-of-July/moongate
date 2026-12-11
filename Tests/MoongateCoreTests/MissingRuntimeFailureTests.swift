import XCTest
import MoongateMobileCore
@testable import MoongateCore

/// 没有 JS 运行时（deno）时 yt-dlp 解不开 YouTube 的 n challenge，最后同样报
/// "Requested format is not available"。这类失败必须被认成「缺组件」并引到安装组件，
/// 不能说成「临时风控」。但那行 "No supported JavaScript runtime" 警告在每次无运行时的
/// YouTube 解析里都会出现，所以私享视频、地区限制、断网等别的失败不能被它带偏。
/// 样本的警告原文取自 yt-dlp 2026.12.6 的 extractor/youtube/_video.py。
final class MissingRuntimeFailureTests: XCTestCase {

    private static let runtimeWarning =
        "WARNING: [youtube] No supported JavaScript runtime could be found. Only deno is enabled by default; to use another runtime add  --js-runtimes RUNTIME[:PATH]  to your command/config. YouTube extraction without a JS runtime has been deprecated, and some formats may be missing. See  https://github.com/yt-dlp/yt-dlp/wiki/EJS  for details on installing one"
    private static let nChallengeWarning =
        "WARNING: [youtube] abc123: n challenge solving failed: Some formats may be missing. Ensure you have a supported JavaScript runtime and challenge solver script distribution installed. Review any warnings presented before this message. For more details, refer to  https://github.com/yt-dlp/yt-dlp/wiki/EJS"
    private static let imagesWarning = "WARNING: Only images are available for download. Use --list-formats to see them"
    private static let formatError =
        "ERROR: [youtube] abc123: Requested format is not available. Use --list-formats for a list of available formats"

    private enum Expected {
        case missing, outdated, restriction, network, other
    }

    private struct Sample {
        let name: String
        let stderr: String
        let analyze: Expected
        let download: Expected
    }

    private static let samples: [Sample] = [
        Sample(
            name: "missing runtime, formats skipped",
            stderr: [runtimeWarning, nChallengeWarning, imagesWarning, formatError].joined(separator: "\n"),
            analyze: .missing, download: .missing
        ),
        Sample(
            name: "missing runtime, only the warning and the format error",
            stderr: [runtimeWarning, formatError].joined(separator: "\n"),
            analyze: .missing, download: .missing
        ),
        Sample(
            name: "missing runtime, no ERROR line but formats degraded",
            stderr: [runtimeWarning, nChallengeWarning, imagesWarning].joined(separator: "\n"),
            analyze: .missing, download: .missing
        ),
        Sample(
            name: "outdated downloader with a runtime present",
            stderr: [
                "WARNING: Your yt-dlp version (2026.06.09) is older than 90 days!",
                "WARNING: [youtube] [jsc] Error solving n challenge request using \"deno\" provider: Error running deno process (returncode: 1)",
                nChallengeWarning, imagesWarning, formatError,
            ].joined(separator: "\n"),
            analyze: .outdated, download: .outdated
        ),
        Sample(
            name: "both signals: runtime wins",
            stderr: [
                "WARNING: Your yt-dlp version (2026.06.09) is older than 90 days!",
                runtimeWarning, nChallengeWarning, imagesWarning, formatError,
            ].joined(separator: "\n"),
            analyze: .missing, download: .missing
        ),
        Sample(
            name: "genuine format error, neither signal",
            stderr: formatError,
            analyze: .restriction, download: .other
        ),
        Sample(
            name: "private video with the runtime warning",
            stderr: [runtimeWarning, "ERROR: [youtube] abc123: Private video. Sign in if you've been granted access to this video"].joined(separator: "\n"),
            analyze: .other, download: .other
        ),
        Sample(
            name: "geo block with the runtime warning",
            stderr: [runtimeWarning, "ERROR: [youtube] abc123: The uploader has not made this video available in your country"].joined(separator: "\n"),
            analyze: .other, download: .other
        ),
        Sample(
            name: "network down with the runtime warning",
            stderr: [runtimeWarning, "ERROR: [youtube] abc123: Unable to download API page: <urlopen error timed out> (caused by TimeoutError('timed out'))"].joined(separator: "\n"),
            analyze: .network, download: .network
        ),
        Sample(
            name: "network drop mid download after degraded formats",
            stderr: [runtimeWarning, nChallengeWarning, "ERROR: unable to download video data: <urlopen error [Errno 54] Connection reset by peer>"].joined(separator: "\n"),
            analyze: .network, download: .network
        ),
        Sample(
            name: "403 with the runtime warning",
            stderr: [runtimeWarning, "ERROR: unable to download video data: HTTP Error 403: Forbidden"].joined(separator: "\n"),
            analyze: .other, download: .restriction
        ),
    ]

    private var savedLanguage: ResolvedLanguage!

    override func setUp() {
        super.setUp()
        savedLanguage = CoreL10n.language
    }

    override func tearDown() {
        CoreL10n.setLanguage(savedLanguage)
        super.tearDown()
    }

    private func check(_ message: String, _ expected: Expected, context: String) {
        let kind = LinkFailureClassifier.classify(diagnostic: message)
        switch expected {
        case .missing:
            XCTAssertEqual(kind, .componentMissing, context)
            XCTAssertFalse(message.contains("风控") || message.contains("風控") || message.contains("risk control"), context)
            // The download mapper appends the raw ERROR line on a second line by design; the headline must not echo it.
            let headline = message.components(separatedBy: .newlines).first ?? message
            XCTAssertFalse(headline.contains("Requested format"), context)
        case .outdated:
            XCTAssertEqual(kind, .componentOutdated, context)
        case .restriction:
            XCTAssertNotEqual(kind, .componentMissing, context)
            XCTAssertNotEqual(kind, .componentOutdated, context)
        case .network:
            XCTAssertEqual(kind, .network, context)
        case .other:
            XCTAssertNotEqual(kind, .componentMissing, context)
            XCTAssertNotEqual(kind, .componentOutdated, context)
        }
    }

    func testAnalyzeMessagesFollowTheSignalPrecedenceInEveryLanguage() {
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            CoreL10n.setLanguage(language)
            for sample in Self.samples {
                let message = YtDlpEngine._testFriendlyAnalyzeMessage(sample.stderr)
                check(message, sample.analyze, context: "analyze \(language) / \(sample.name): \(message)")
            }
        }
    }

    func testDownloadReasonsFollowTheSignalPrecedenceInEveryLanguage() {
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            CoreL10n.setLanguage(language)
            for sample in Self.samples {
                let reason = YtDlpEngine._testFriendlyDownloadReason(stderrTail: sample.stderr)
                check(reason, sample.download, context: "download \(language) / \(sample.name): \(reason)")
            }
        }
    }

    func testGenuineFormatErrorKeepsTheTemporaryRestrictionMessage() {
        CoreL10n.setLanguage(.zhHans)
        let message = YtDlpEngine._testFriendlyAnalyzeMessage(Self.formatError)
        XCTAssertTrue(message.contains("风控"), message)
    }
}
