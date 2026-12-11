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
        var deno = false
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
            analyze: .outdated, download: .outdated, deno: true
        ),
        Sample(
            name: "outdated signals but deno not installed (signed-in session, no runtime warning)",
            stderr: [nChallengeWarning, imagesWarning, formatError].joined(separator: "\n"),
            analyze: .missing, download: .missing
        ),
        Sample(
            name: "challenge failed and no formats left, deno installed",
            stderr: [nChallengeWarning, "ERROR: [youtube] abc123: No video formats found!; please report this issue on https://github.com/yt-dlp/yt-dlp/issues?q= , filling out the appropriate issue template. Confirm you are on the latest version using yt-dlp -U"].joined(separator: "\n"),
            analyze: .outdated, download: .outdated, deno: true
        ),
        Sample(
            name: "runtime missing and no formats left",
            stderr: [runtimeWarning, nChallengeWarning, "ERROR: [youtube] abc123: No video formats found!; please report this issue"].joined(separator: "\n"),
            analyze: .missing, download: .missing
        ),
        Sample(
            name: "ordinary unsupported link keeps its own kind",
            stderr: "ERROR: [generic] example: No video formats found!; please report this issue",
            analyze: .other, download: .other, deno: true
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
                let message = YtDlpEngine._testFriendlyAnalyzeMessage(sample.stderr, denoInstalled: sample.deno)
                check(message, sample.analyze, context: "analyze \(language) / \(sample.name): \(message)")
            }
        }
    }

    func testDownloadReasonsFollowTheSignalPrecedenceInEveryLanguage() {
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            CoreL10n.setLanguage(language)
            for sample in Self.samples {
                let reason = YtDlpEngine._testFriendlyDownloadReason(stderrTail: sample.stderr, denoInstalled: sample.deno)
                check(reason, sample.download, context: "download \(language) / \(sample.name): \(reason)")
            }
        }
    }

    func testGenuineFormatErrorKeepsTheTemporaryRestrictionMessage() {
        CoreL10n.setLanguage(.zhHans)
        let message = YtDlpEngine._testFriendlyAnalyzeMessage(Self.formatError, denoInstalled: false)
        XCTAssertTrue(message.contains("风控"), message)
    }

    // MARK: - DRM, outdated gate, deno present, leftovers

    private static let drmWarning =
        "WARNING: This video is drm protected and only images are available for download. use --list-formats to see them"

    func testDRMVideoIsNeitherMissingNorOutdatedWithOrWithoutRuntime() {
        for stderr in [
            [Self.drmWarning, Self.formatError].joined(separator: "\n"),
            [Self.runtimeWarning, Self.nChallengeWarning, Self.drmWarning, Self.formatError].joined(separator: "\n"),
        ] {
            for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
                CoreL10n.setLanguage(language)
                for deno in [false, true] {
                    let analyze = YtDlpEngine._testFriendlyAnalyzeMessage(stderr, denoInstalled: deno)
                    let download = YtDlpEngine._testFriendlyDownloadReason(stderrTail: stderr, denoInstalled: deno)
                    for message in [analyze, download] {
                        XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: message), .unsupported, message)
                        XCTAssertTrue(message.contains("DRM"), message)
                    }
                }
            }
        }
    }

    /// yt-dlp prints this for videos that still have downloadable formats (extractor/youtube/_video.py).
    func testSkippedDRMFormatsWarningDoesNotLabelOtherFailuresAsDRM() {
        let skipped = "WARNING: [youtube] abc123: Some web client https formats have been skipped as they are DRM protected. "
        CoreL10n.setLanguage(.zhHans)
        for tail in ["ERROR: unable to write data: [Errno 28] No space left on device", Self.formatError] {
            let stderr = [skipped, tail].joined(separator: "\n")
            for message in [
                YtDlpEngine._testFriendlyAnalyzeMessage(stderr),
                YtDlpEngine._testFriendlyDownloadReason(stderrTail: stderr),
            ] {
                XCTAssertFalse(message.contains("有 DRM 保护"), message)
                XCTAssertNotEqual(LinkFailureClassifier.classify(diagnostic: message), .unsupported, message)
            }
        }
    }

    func testLaterUnrelatedErrorAfterChallengeWarningIsNotOutdated() {
        let tails = [
            "ERROR: unable to write data: [Errno 28] No space left on device",
            "ERROR: unable to download video data: <urlopen error [Errno 54] Connection reset by peer>",
            "ERROR: unable to open file for writing: [Errno 13] Permission denied",
        ]
        CoreL10n.setLanguage(.zhHans)
        for tail in tails {
            let stderr = [Self.nChallengeWarning, tail].joined(separator: "\n")
            let download = YtDlpEngine._testFriendlyDownloadReason(stderrTail: stderr)
            XCTAssertNotEqual(LinkFailureClassifier.classify(diagnostic: download), .componentOutdated, download)
            XCTAssertFalse(download.contains("版本过旧"), download)
            let analyze = YtDlpEngine._testFriendlyAnalyzeMessage(stderr)
            XCTAssertNotEqual(LinkFailureClassifier.classify(diagnostic: analyze), .componentOutdated, analyze)
        }
        // A signature extraction error as the last line is itself an outdated signal.
        let sig = "WARNING: [youtube] abc123: n challenge solving failed\nERROR: [youtube] abc123: Signature extraction failed: Some formats may be missing"
        XCTAssertEqual(
            LinkFailureClassifier.classify(diagnostic: YtDlpEngine._testFriendlyAnalyzeMessage(sig)),
            .componentOutdated
        )
    }

    func testRuntimeFailureWithDenoInstalledOpensTheUpdatePath() {
        let stderr = [Self.runtimeWarning, Self.nChallengeWarning, Self.imagesWarning, Self.formatError].joined(separator: "\n")
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            CoreL10n.setLanguage(language)
            let analyze = YtDlpEngine._testFriendlyAnalyzeMessage(stderr, denoInstalled: true)
            let download = YtDlpEngine._testFriendlyDownloadReason(stderrTail: stderr, denoInstalled: true)
            XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: analyze), .componentOutdated, analyze)
            XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: download), .componentOutdated, download)
            let missing = YtDlpEngine._testFriendlyAnalyzeMessage(stderr, denoInstalled: false)
            XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: missing), .componentMissing, missing)
        }
    }

    func testCancelCleanupRemovesOnlyStreamsNamedInThisRunsOutput() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mg-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ownLines = [
            "[download] Destination: \(dir.path)/Title [abc123].f137.mp4",
            "[download] Destination: \(dir.path)/Title [abc123].fhls-audio-en.mp4",
            "[download] Destination: \(dir.path)/Title [abc123].fhttp-dash-audio.m4a",
            "[Merger] Merging formats into \"\(dir.path)/Title [abc123].mp4\"",
        ]
        let own = Set(ownLines.flatMap { YtDlpEngine.ownOutputNames(fromLine: $0) })
        XCTAssertTrue(own.contains("Title [abc123].temp.mp4"))
        let removed = [
            "Title [abc123].f137.mp4", "Title [abc123].fhls-audio-en.mp4", "Title [abc123].fhttp-dash-audio.m4a",
            "Title [abc123].temp.mp4", "Title [abc123].f999.mp4.part",
        ]
        let kept = [
            // Not named by this run: a finished stream of another task for the same video.
            "Title [abc123].f136.mp4", "Title [abc123].fhls-1080.mp4",
            // Never a stream leftover.
            "Title [abc123].mp4", "Title [abc123].fr.srt", "Title [abc123].fil.vtt", "Title [abc123].en.srt",
            // Other videos and names without the id.
            "Title [abc1234].f137.mp4", "Title [other].f137.mp4", "Title [other].temp.mp4",
            "Title abc123.f137.mp4", "Title [abc123] notes.f137.txt",
        ]
        for name in removed + kept {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data("x".utf8))
        }
        YtDlpEngine._testCleanupTemporaryFiles(in: dir, videoID: "abc123", ownOutputNames: own)
        for name in removed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), name)
        }
        for name in kept {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), name)
        }
    }

    func testSeparateStreamNamingRule() {
        for name in [
            "T [x].f137.mp4", "T [x].f251-drc.webm", "T [x].f30080.mp4", "T [x].fhls-1080p.mp4",
            "T [x].fhls-audio-en.mp4", "T [x].fhls-fastly_skyfire-audio-high-Original.mp4",
            "T [x].fhttp-dash-audio.m4a", "T [x].fdash-video=1000.mp4", "T [x].fhttps-720.mp4", "T [x].temp.mp4",
            "T [x] 2.f137.mp4", "T [x] 12.temp.mp4",
        ] {
            XCTAssertTrue(DownloadIntermediateNaming.isSeparateStream(fileName: name), name)
        }
        for name in [
            "T [x].fr.srt", "T [x].fil.vtt", "T [x].fr.mp4", "T [x].fil.mp4", "T [x].mp4", "T [x].en.srt",
            "T.f137.mp4", "T.temp.mp4", "T [x].f137.srt", "T [x] notes.f137.mp4", "T [x] 2.mp4",
        ] {
            XCTAssertFalse(DownloadIntermediateNaming.isSeparateStream(fileName: name), name)
        }
    }
}
