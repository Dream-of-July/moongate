import XCTest
@testable import Moongate
@testable import MoongateCore

@MainActor
final class NewDownloadFlowTests: XCTestCase {
    private let link = "https://www.youtube.com/watch?v=abc123"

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

    func testMissingAndOutdatedComponentsOfferComponentSetup() {
        let missing = ViewModel.newDownloadIssue(
            for: MoongateError.binaryNotFound("yt-dlp"),
            urlString: link,
            title: nil
        )
        XCTAssertEqual(missing.kind, .componentMissing)
        XCTAssertEqual(missing.recovery, .components)
        XCTAssertTrue(missing.reason.contains("yt-dlp"))

        let outdated = ViewModel.newDownloadIssue(
            for: MoongateError.analyzeFailed(
                "ERROR: [youtube] abc123: Unable to extract player response; please report this issue, Confirm you are on the latest version using yt-dlp -U"
            ),
            urlString: link,
            title: nil
        )
        XCTAssertEqual(outdated.kind, .componentOutdated)
        XCTAssertEqual(outdated.recovery, .components)
        XCTAssertNotNil(outdated.detail, "原始报错只作为补充说明保留")
    }

    func testNetworkFailuresOfferRetryAndUnsupportedLinksOfferNothing() {
        let network = ViewModel.newDownloadIssue(
            for: MoongateError.analyzeFailed("ERROR: Unable to download webpage: <urlopen error timed out>"),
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
    func testOutdatedComponentFailureOpensTheComponentSheetForUpdating() {
        let outdated = NewDownloadIssue(
            url: link, host: "youtube.com", reason: "r",
            kind: .componentOutdated, recovery: .components, keepsLink: true
        )
        let missing = NewDownloadIssue(
            url: link, host: "youtube.com", reason: "r",
            kind: .componentMissing, recovery: .components, keepsLink: true
        )
        let network = NewDownloadIssue(
            url: link, host: "youtube.com", reason: "r",
            kind: .network, recovery: .retry, keepsLink: true
        )

        XCTAssertEqual(ViewModel.componentSetupPurpose(for: [outdated]), .update)
        XCTAssertEqual(ViewModel.componentSetupPurpose(for: [missing, outdated]), .update)
        XCTAssertEqual(ViewModel.componentSetupPurpose(for: [missing]), .setup)
        XCTAssertEqual(ViewModel.componentSetupPurpose(for: [network]), .setup)
        XCTAssertEqual(ViewModel.componentSetupPurpose(for: []), .setup)
    }

    func testOutdatedDownloaderDiagnosticRoutesToComponentRecovery() {
        let issue = ViewModel.newDownloadIssue(
            for: MoongateError.analyzeFailed("ERROR: [youtube] abc: nsig extraction failed: You may need to update yt-dlp"),
            urlString: link,
            title: nil
        )
        XCTAssertEqual(issue.kind, .componentOutdated)
        XCTAssertEqual(issue.recovery, .components)
        XCTAssertEqual(ViewModel.componentSetupPurpose(for: [issue]), .update)
    }
}
