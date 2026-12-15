import XCTest
@testable import Moongate
@testable import MoongateCore

@MainActor
final class NewDownloadFlowTests: XCTestCase {
    private let link = "https://www.youtube.com/watch?v=abc123"

    /// The error the engine throws for this yt-dlp output: classified where it ran.
    private func classified(_ stderr: String, stage: FailureStage = .analyze) throws -> ClassifiedError {
        try XCTUnwrap(YtDlpEngine.classifiedFailure(
            stderr: stderr, url: link, stage: stage, hasCookies: false, denoInstalled: { true },
            log: DiagnosticLog(knownSecrets: { [] }), recent: RecentFailures()
        ))
    }

    func testResultKeepsOnlyLinksThatDidNotStart() {
        var result = NewDownloadResult()
        result.startedCount = 1
        result.issues = [
            NewDownloadIssue(url: "https://a.example/1", host: "a.example", reason: "r", recovery: .retry, keepsLink: true),
            NewDownloadIssue(url: "https://a.example/1", host: "a.example", reason: "r", recovery: .retry, keepsLink: true),
            NewDownloadIssue(url: "https://b.example/2", host: "b.example", reason: "added", recovery: .none, keepsLink: false),
            NewDownloadIssue(url: "", host: "", reason: "notice", recovery: .translationSettings, keepsLink: false),
        ]

        XCTAssertEqual(result.remainingLinks, ["https://a.example/1"])
        XCTAssertFalse(result.isCompleteSuccess, "还有需要处理的条目时 Sheet 不能自己收起")
    }

    func testResultIsCompleteOnlyWhenSomethingStartedAndNothingNeedsAttention() {
        var result = NewDownloadResult()
        XCTAssertFalse(result.isCompleteSuccess, "什么都没开始不算成功")

        result.startedCount = 2
        XCTAssertTrue(result.isCompleteSuccess)

        result.wasCancelled = true
        XCTAssertFalse(result.isCompleteSuccess)

        var duplicatesOnly = NewDownloadResult()
        duplicatesOnly.duplicateCount = 1
        XCTAssertTrue(duplicatesOnly.isCompleteSuccess, "已在下载的链接不需要留在输入框")
    }

    func testLoginErrorsRouteToTheSiteLoginAndKeepTheLink() {
        let simple = ViewModel.newDownloadIssue(
            for: MoongateError.loginRequired("youtube.com"),
            urlString: link,
            title: "Demo"
        )
        XCTAssertEqual(simple.kind, .loginRequired)
        XCTAssertEqual(simple.recovery, .login(site: "youtube.com", url: URL(string: link)))
        XCTAssertTrue(simple.keepsLink)
        XCTAssertEqual(simple.url, link)
        XCTAssertEqual(simple.host, "youtube.com")
        XCTAssertEqual(simple.title, "Demo")

        let verified = ViewModel.newDownloadIssue(
            for: MoongateError.siteCookieRequired(
                site: "youtube.com",
                url: "https://youtu.be/abc123",
                reason: "YouTube asked to confirm sign-in."
            ),
            urlString: link,
            title: nil
        )
        XCTAssertEqual(verified.kind, .loginRequired)
        XCTAssertEqual(verified.recovery, .login(site: "youtube.com", url: URL(string: "https://youtu.be/abc123")))
        XCTAssertEqual(verified.reason, "YouTube asked to confirm sign-in.")
    }

    func testMissingAndOutdatedComponentsOfferComponentSetup() throws {
        let missing = ViewModel.newDownloadIssue(
            for: MoongateError.binaryNotFound("yt-dlp"),
            urlString: link,
            title: nil
        )
        XCTAssertEqual(missing.kind, .componentMissing)
        XCTAssertEqual(missing.recovery, .components)
        // The component's name is a tool name: the card says the app's sentence, and the
        // name stays in the detail (tooltip, diagnostics).
        XCTAssertEqual(missing.reason, CoreL10n.t(L.Download.failureComponentsNeeded))
        XCTAssertFalse(missing.reason.contains("yt-dlp"))
        XCTAssertEqual(missing.detail, "yt-dlp")

        let outdated = ViewModel.newDownloadIssue(
            for: try classified(
                "ERROR: [youtube] abc123: Unable to extract player response; please report this issue, Confirm you are on the latest version using yt-dlp -U"
            ),
            urlString: link,
            title: nil
        )
        XCTAssertEqual(outdated.kind, .componentOutdated)
        XCTAssertEqual(outdated.recovery, .components)
        XCTAssertNotNil(outdated.detail, "原始报错只作为补充说明保留")
    }

    func testNetworkFailuresOfferRetryAndUnsupportedLinksOfferNothing() throws {
        let network = ViewModel.newDownloadIssue(
            for: try classified("ERROR: Unable to download webpage: <urlopen error timed out>"),
            urlString: link,
            title: nil
        )
        XCTAssertEqual(network.kind, .network)
        XCTAssertEqual(network.recovery, .retry)

        let unsupported = ViewModel.newDownloadIssue(
            for: MoongateError.sniffFailed(""),
            urlString: "https://example.com/page",
            title: nil
        )
        XCTAssertEqual(unsupported.kind, .unsupported)
        XCTAssertEqual(unsupported.recovery, NewDownloadIssue.Recovery.none)
        XCTAssertFalse(unsupported.reason.isEmpty)
        XCTAssertTrue(unsupported.keepsLink)
    }

    func testUnknownFailuresShowASanitizedOneLineReason() {
        let issue = ViewModel.newDownloadIssue(
            for: MoongateError.analyzeFailed(
                "ERROR: Video unavailable https://cdn.example.com/a?token=SECRET1 cookie=SECRET2\nsecond line"
            ),
            urlString: link,
            title: nil
        )

        XCTAssertEqual(issue.kind, .other)
        XCTAssertEqual(issue.recovery, .retry)
        XCTAssertTrue(issue.reason.hasPrefix("Video unavailable"))
        XCTAssertFalse(issue.reason.contains("SECRET1"))
        XCTAssertFalse(issue.reason.contains("SECRET2"))
        XCTAssertFalse(issue.reason.contains("\n"))
    }

    /// The app's own sentences are shown as they are. What the downloader said, once the
    /// engine classified it, is not a sentence for people: the card says the app's
    /// sentence and the downloader's words stay in the detail (tooltip, diagnostics).
    func testTheDownloadersOwnWordsGoToTheDetail() throws {
        let raw = "ERROR: [youtube] abc123: Video unavailable https://cdn.example.com/a?token=SECRET1"
        let downloader = ViewModel.newDownloadIssue(for: try classified(raw), urlString: link, title: nil)
        XCTAssertEqual(downloader.reason, CoreL10n.t(L.Download.failureUnknown))
        let detail = try XCTUnwrap(downloader.detail)
        XCTAssertTrue(detail.contains("Video unavailable"), detail)
        XCTAssertFalse(detail.contains("SECRET1"))
        XCTAssertEqual(downloader.recovery, .retry)

        let sniffed = ViewModel.newDownloadIssue(
            for: MoongateError.sniffFailed(CoreL10n.t(L.Core.pageLoadFailed)),
            urlString: "https://example.com/page",
            title: nil
        )
        XCTAssertEqual(sniffed.reason, CoreL10n.t(L.Core.pageLoadFailed), "The app's own sentence, as it is")
        XCTAssertNil(sniffed.detail)
    }
    /// yt-dlp and deno are the app's to repair; only ffmpeg still opens the component sheet.
    /// The card's classified failure says which component; the text is never read.
    func testComponentFailuresRouteToTheAppsOwnRepairOrToTheSheetForFfmpeg() {
        func issue(_ kind: FailureKind, component: FailureComponent? = nil, reason: String = "r") -> NewDownloadIssue {
            NewDownloadIssue(
                url: link, host: "youtube.com", reason: reason,
                kind: kind.linkFailureKind, recovery: kind == .network ? .retry : .components, keepsLink: true,
                failure: MoongateCore.Failure(kind: kind, stage: .analyze, component: component)
            )
        }
        let noFfmpegProblem: () -> Bool = { false }
        XCTAssertEqual(DownloadComponentRepair.repair(for: issue(.componentOutdated), ffmpegMissing: noFfmpegProblem),
                       .update(.outdatedDownloader))
        XCTAssertEqual(
            DownloadComponentRepair.repair(for: issue(.componentMissing, component: .deno), ffmpegMissing: noFfmpegProblem),
            .update(.missingScriptRuntime)
        )
        XCTAssertEqual(
            DownloadComponentRepair.repair(for: issue(.componentMissing, component: .ytDlp), ffmpegMissing: noFfmpegProblem),
            .install
        )
        XCTAssertEqual(
            DownloadComponentRepair.repair(for: issue(.componentMissing, component: .ffmpeg), ffmpegMissing: noFfmpegProblem),
            .homebrewSheet
        )
        // A failure that names no component: whether ffmpeg is there decides.
        XCTAssertEqual(DownloadComponentRepair.repair(for: issue(.componentMissing), ffmpegMissing: { true }), .homebrewSheet)
        XCTAssertEqual(DownloadComponentRepair.repair(for: issue(.componentMissing), ffmpegMissing: { false }), .install)
        XCTAssertNil(DownloadComponentRepair.repair(for: issue(.network), ffmpegMissing: noFfmpegProblem))
        // A sentence that names a component but carries no classification is not re-read.
        let untyped = NewDownloadIssue(
            url: link, host: "youtube.com", reason: "缺少下载组件 yt-dlp。",
            kind: .componentMissing, recovery: .components, keepsLink: true
        )
        XCTAssertNil(DownloadComponentRepair.repair(for: untyped, ffmpegMissing: noFfmpegProblem))
    }

    func testOutdatedDownloaderDiagnosticRoutesToComponentRecovery() throws {
        let issue = ViewModel.newDownloadIssue(
            for: try classified("ERROR: [youtube] abc: nsig extraction failed: You may need to update yt-dlp"),
            urlString: link,
            title: nil
        )
        XCTAssertEqual(issue.kind, .componentOutdated)
        XCTAssertEqual(issue.recovery, .components)
        XCTAssertEqual(DownloadComponentRepair.repair(for: issue, ffmpegMissing: { false }), .update(.outdatedDownloader))
    }

    /// A failed download routes by the failure the engine classified: a missing binary
    /// (thrown classified by `ytDlpPath` / `ffmpegDirectory`), then the yt-dlp output.
    func testDownloadFailuresRouteByTheirClassifiedFailure() throws {
        for (name, component, expected) in [
            ("yt-dlp", FailureComponent.ytDlp, DownloadComponentRepair.install),
            ("ffmpeg", .ffmpeg, .homebrewSheet),
        ] {
            let missing = ClassifiedError(
                failure: MoongateCore.Failure(kind: .componentMissing, component: component),
                legacy: .binaryNotFound(name)
            )
            XCTAssertEqual(DownloadComponentRepair.repair(for: missing, ffmpegMissing: { false }), expected, name)
        }
        let outdated = try classified(
            "ERROR: [youtube] abc: nsig extraction failed: You may need to update yt-dlp", stage: .download
        )
        XCTAssertEqual(
            DownloadComponentRepair.repair(for: outdated, ffmpegMissing: { false }),
            .update(.outdatedDownloader)
        )
        let forbidden = try classified("ERROR: unable to download video data: HTTP Error 403: Forbidden", stage: .download)
        XCTAssertNil(DownloadComponentRepair.repair(for: forbidden, ffmpegMissing: { false }))
        // An error the engine did not classify has no component repair, whatever its text says.
        XCTAssertNil(DownloadComponentRepair.repair(
            for: MoongateError.downloadFailed("下载组件版本过旧，解不开网站现在的播放器校验。请更新下载组件后重试。"),
            ffmpegMissing: { false }
        ))
    }
}
