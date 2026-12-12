import XCTest
import MoongateMobileCore
@testable import MoongateCore

/// The classifier must agree with what the engine and the UI decide today.
/// Fixtures: `Tests/fixtures/stderr` (reconstructed from yt-dlp's message
/// texts; see the README there).
final class FailureClassifierTests: XCTestCase {
    private struct Case {
        let file: String
        let url: String
        var hasCookies = false
        var denoInstalled = true
        let stage: FailureStage
        let kind: FailureKind
        var variant: LoginVariant?
        var component: FailureComponent?
    }

    private static let youtube = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
    private static let bilibili = "https://www.bilibili.com/video/BV1GJ411x7h7"

    private static let cases: [Case] = [
        // Sign-in
        Case(file: "bilibili-87007-members-only.txt", url: bilibili, hasCookies: true, stage: .analyze,
             kind: .loginRequired, variant: .membersOnly),
        Case(file: "bilibili-87008-members-only.txt", url: bilibili, stage: .download,
             kind: .loginRequired, variant: .membersOnly),
        Case(file: "bilibili-412-precondition-failed.txt", url: bilibili, stage: .analyze,
             kind: .loginRequired, variant: .signIn),
        Case(file: "bilibili-403-download.txt", url: bilibili, stage: .download,
             kind: .loginRequired, variant: .signIn),
        Case(file: "youtube-sign-in-not-a-bot.txt", url: youtube, stage: .analyze,
             kind: .loginRequired, variant: .signIn),
        Case(file: "youtube-sign-in-not-a-bot.txt", url: youtube, hasCookies: true, stage: .sniff,
             kind: .loginRequired, variant: .expired),
        Case(file: "youtube-403-download.txt", url: youtube, stage: .download,
             kind: .loginRequired, variant: .signIn),
        Case(file: "youtube-403-download.txt", url: youtube, hasCookies: true, stage: .download,
             kind: .loginRequired, variant: .expired),
        Case(file: "youtube-private-video.txt", url: "https://www.youtube.com/watch?v=aqz-KE-bpKQ", stage: .analyze,
             kind: .loginRequired, variant: .signIn),
        Case(file: "generic-webpage-403.txt", url: "https://videos.example.org/watch/1234", stage: .sniff,
             kind: .loginRequired, variant: .signIn),
        // Risk control
        Case(file: "bilibili-412-precondition-failed.txt", url: bilibili, hasCookies: true, stage: .analyze,
             kind: .rateLimited),
        Case(file: "youtube-requested-format-unavailable.txt", url: youtube, stage: .analyze, kind: .rateLimited),
        // 403 that signing in does not fix
        Case(file: "bilibili-403-download.txt", url: bilibili, hasCookies: true, stage: .download, kind: .accessDenied),
        Case(file: "cdn-403-download.txt", url: "https://media.example.net/clips/intro.mp4", stage: .download,
             kind: .accessDenied),
        // Components
        Case(file: "youtube-no-js-runtime.txt", url: youtube, denoInstalled: false, stage: .analyze,
             kind: .componentMissing, component: .deno),
        Case(file: "youtube-no-js-runtime.txt", url: youtube, denoInstalled: false, stage: .download,
             kind: .componentMissing, component: .deno),
        Case(file: "youtube-no-js-runtime.txt", url: youtube, denoInstalled: true, stage: .analyze,
             kind: .componentOutdated, component: .deno),
        Case(file: "youtube-nsig-outdated.txt", url: youtube, stage: .analyze, kind: .componentOutdated, component: .ytDlp),
        Case(file: "youtube-nsig-outdated.txt", url: youtube, stage: .download, kind: .componentOutdated, component: .ytDlp),
        Case(file: "youtube-unable-to-extract.txt", url: youtube, stage: .analyze, kind: .componentOutdated, component: .ytDlp),
        Case(file: "ffmpeg-not-installed.txt", url: youtube, stage: .download, kind: .componentMissing, component: .ffmpeg),
        // DRM, unsupported
        Case(file: "drm-protected.txt", url: "https://www.nicovideo.jp/watch/so12345678", stage: .analyze,
             kind: .drmProtected),
        Case(file: "drm-protected.txt", url: "https://www.nicovideo.jp/watch/so12345678", stage: .download,
             kind: .drmProtected),
        Case(file: "unsupported-url.txt", url: "https://example.com/about", stage: .sniff, kind: .unsupported),
        // Network
        Case(file: "dns-errno-8.txt", url: youtube, stage: .analyze, kind: .network),
        Case(file: "dns-errno-8.txt", url: youtube, stage: .download, kind: .network),
        Case(file: "read-timed-out-download.txt", url: youtube, stage: .download, kind: .network),
        // Disk and folder
        Case(file: "no-space-left.txt", url: youtube, stage: .download, kind: .diskFull),
        Case(file: "permission-denied.txt", url: youtube, stage: .download, kind: .folderNotWritable),
        // Download retry noise, then a last ERROR line that names another cause: the
        // shown text (sentence + last line) has always been classified by that line.
        Case(file: "download-timeout-retries-then-ffmpeg-missing.txt", url: youtube, stage: .download,
             kind: .componentMissing, component: .ffmpeg),
        Case(file: "download-403-retries-then-player-extract.txt", url: youtube, stage: .download,
             kind: .componentOutdated, component: .ytDlp),
        Case(file: "download-403-retries-then-timeout.txt", url: youtube, stage: .download, kind: .network),
        Case(file: "download-timeout-retries-then-no-formats.txt", url: "https://media.example.net/clips/intro",
             stage: .download, kind: .unsupported),
        Case(file: "download-no-space-then-unsupported.txt", url: "https://media.example.net/clips/intro",
             stage: .download, kind: .unsupported),
        // Everything else
        Case(file: "download-rename-no-such-file.txt", url: youtube, stage: .download, kind: .other),
        Case(file: "video-unavailable.txt", url: "https://www.youtube.com/watch?v=aaaaaaaaaaa", stage: .analyze,
             kind: .other),
        Case(file: "youtube-requested-format-unavailable.txt", url: youtube, stage: .download, kind: .other),
        Case(file: "bilibili-412-precondition-failed.txt", url: bilibili, hasCookies: true, stage: .download,
             kind: .other),
    ]

    private static func fixture(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures/stderr")
            .appendingPathComponent(name)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func classify(_ c: Case, stderr: String) -> MoongateCore.Failure {
        FailureClassifier.classify(
            stderr: stderr,
            host: CookieSites.host(ofURLString: c.url) ?? "",
            hasCookies: c.hasCookies,
            denoInstalled: c.denoInstalled,
            stage: c.stage
        )
    }

    /// Today's outcome: the typed login error, else the text classification of
    /// the sentence the engine produces for that stage.
    private func todayKind(_ c: Case, stderr: String) -> LinkFailureKind {
        if YtDlpEngine._testLoginRequired(stderr: stderr, url: c.url, hasCookies: c.hasCookies) != nil {
            return .loginRequired
        }
        let message: String
        if c.stage == .download {
            message = YtDlpEngine._testFriendlyDownloadReason(stderrTail: stderr, denoInstalled: c.denoInstalled)
        } else if let risk = YtDlpEngine._testRiskControlMessage(stderr: stderr, host: URL(string: c.url)?.host ?? "") {
            message = risk
        } else {
            message = YtDlpEngine._testFriendlyAnalyzeMessage(stderr, denoInstalled: c.denoInstalled)
        }
        return LinkFailureClassifier.classify(diagnostic: message)
    }

    func testEveryFixtureHasTheExpectedKind() throws {
        for c in Self.cases {
            let failure = classify(c, stderr: try Self.fixture(c.file))
            let label = "\(c.file) [\(c.stage.rawValue), cookies \(c.hasCookies), deno \(c.denoInstalled)]"
            XCTAssertEqual(failure.kind, c.kind, label)
            XCTAssertEqual(failure.stage, c.stage, label)
            XCTAssertEqual(failure.loginVariant, c.variant, label)
            if let component = c.component {
                XCTAssertEqual(failure.component, component, label)
            }
        }
    }

    func testKindMatchesTodaysOutcomeInEveryLanguage() throws {
        let saved = CoreL10n.language
        defer { CoreL10n.setLanguage(saved) }
        for language in ResolvedLanguage.allCases {
            CoreL10n.setLanguage(language)
            for c in Self.cases {
                let stderr = try Self.fixture(c.file)
                XCTAssertEqual(
                    classify(c, stderr: stderr).kind.linkFailureKind,
                    todayKind(c, stderr: stderr),
                    "\(c.file) [\(c.stage.rawValue), cookies \(c.hasCookies), \(language)]"
                )
            }
        }
    }

    func testLoginSiteMatchesTheTypedError() throws {
        for c in Self.cases where c.kind == .loginRequired {
            let stderr = try Self.fixture(c.file)
            guard case .siteCookieRequired(let site, _, _)? =
                YtDlpEngine._testLoginRequired(stderr: stderr, url: c.url, hasCookies: c.hasCookies) else {
                XCTFail("no typed login error for \(c.file)")
                continue
            }
            XCTAssertEqual(classify(c, stderr: stderr).site, site, c.file)
        }
    }

    func testComponentCauseIsTheWrappedRule() throws {
        for c in Self.cases {
            let stderr = try Self.fixture(c.file)
            XCTAssertEqual(YtDlpEngine.componentFailureKind(stderr: stderr), FailureClassifier.componentCause(stderr: stderr), c.file)
        }
        XCTAssertEqual(
            FailureClassifier.componentCause(stderr: try Self.fixture("youtube-no-js-runtime.txt")),
            .missingScriptRuntime
        )
        XCTAssertEqual(
            FailureClassifier.componentCause(stderr: try Self.fixture("youtube-nsig-outdated.txt")),
            .outdatedDownloader
        )
        XCTAssertNil(FailureClassifier.componentCause(stderr: try Self.fixture("drm-protected.txt")))
    }

    func testEveryFixtureIsUsedAndHoldsNoSecrets() throws {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures/stderr")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".txt") }
        XCTAssertEqual(Set(files), Set(Self.cases.map(\.file)))
        let redactor = DiagnosticRedactor(homeDirectory: NSHomeDirectory())
        for file in files {
            let text = try Self.fixture(file)
            // Redaction may only drop URL queries (public video ids); nothing else may change.
            let withoutQueries = DiagnosticRedactor.redactURLs(in: text)
            XCTAssertEqual(redactor.redact(text), withoutQueries.trimmingCharacters(in: .newlines), file)
        }
    }

    func testDetailIsTheSanitizedLastErrorLine() throws {
        let failure = FailureClassifier.classify(
            stderr: try Self.fixture("permission-denied.txt"),
            host: "www.youtube.com", hasCookies: false, denoInstalled: true, stage: .download,
            occurredAt: Date(timeIntervalSince1970: 1)
        )
        XCTAssertEqual(
            failure.detail,
            "unable to open for writing: [Errno 13] Permission denied: 'Sample [dQw4w9WgXcQ].f137.mp4.part'"
        )
        XCTAssertEqual(failure.occurredAt, Date(timeIntervalSince1970: 1))
    }
}
