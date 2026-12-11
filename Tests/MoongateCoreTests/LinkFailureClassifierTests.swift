import XCTest
import MoongateMobileCore

final class LinkFailureClassifierTests: XCTestCase {
    func testClassifiesUnsupportedLinks() {
        XCTAssertEqual(
            LinkFailureClassifier.classify(diagnostic: "ERROR: Unsupported URL: https://example.com/page"),
            .unsupported
        )
        XCTAssertEqual(
            LinkFailureClassifier.classify(diagnostic: "ERROR: [generic] 'abc' is not a valid URL"),
            .unsupported
        )
    }

    func testClassifiesNetworkAndProxyFailures() {
        let samples = [
            "ERROR: Unable to download webpage: <urlopen error [Errno 61] Connection refused>",
            "ERROR: [youtube] abc: Unable to download API page: The read operation timed out",
            "ERROR: unable to connect to proxy: Tunnel connection failed: 502 Bad Gateway",
            "ERROR: [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed",
            "解析失败：网络连接不稳定或被中断。若在中国大陆访问 YouTube 等站点，请确认代理/VPN 已开启且工作正常，再重试。",
            "解析失敗：網路連線不穩或被中斷。",
            "Parsing failed because the network connection was unstable or interrupted.",
        ]
        for sample in samples {
            XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: sample), .network, sample)
        }
    }

    func testClassifiesExtractorProblemsAsOutdatedComponent() {
        let samples = [
            "ERROR: [youtube] abc: Unable to extract initial player response; please report this issue on https://github.com/yt-dlp/yt-dlp/issues , Confirm you are on the latest version using yt-dlp -U",
            "ERROR: [youtube] abc: nsig extraction failed: Some formats may be missing",
            "ERROR: [youtube] abc: Signature extraction failed",
        ]
        for sample in samples {
            XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: sample), .componentOutdated, sample)
        }
    }

    func testClassifiesMissingScriptRuntimeAsMissingComponent() {
        XCTAssertEqual(
            LinkFailureClassifier.classify(
                diagnostic: "WARNING: [youtube] No supported JavaScript runtime could be found."
            ),
            .componentMissing
        )
    }

    func testUnknownAndEmptyDiagnosticsStayOther() {
        XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: ""), .other)
        XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: "   \n"), .other)
        XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: "ERROR: Video unavailable"), .other)
        XCTAssertNotEqual(
            LinkFailureClassifier.classify(diagnostic: "ERROR: Sign in to confirm you're not a bot"),
            .loginRequired,
            "登录类失败只能来自上游的类型化错误"
        )
    }

    func testSanitizedReasonKeepsOneLineAndDropsErrorPrefix() {
        let reason = LinkFailureClassifier.sanitizedReason("\n  ERROR: Video unavailable  \nsecond line")
        XCTAssertEqual(reason, "Video unavailable")
    }

    func testSanitizedReasonNeverShowsQueryTokensCredentialsOrLocalPaths() {
        let raw = "ERROR: failed https://cdn.example.com/v/1.m3u8?token=abc123&sig=zzz "
            + "Cookie: SESSDATA=topsecret; using /Users/qiyue/Library/Application Support/Moongate/cookies/youtube.txt "
            + "and C:\\Users\\qiyue\\AppData\\cookies.txt password=hunter2"
        let reason = LinkFailureClassifier.sanitizedReason(raw, limit: 400)

        XCTAssertTrue(reason.contains("https://cdn.example.com/v/1.m3u8"))
        for secret in ["abc123", "zzz", "topsecret", "hunter2", "/Users/qiyue", "C:\\Users", "AppData"] {
            XCTAssertFalse(reason.contains(secret), "不应显示 \(secret)：\(reason)")
        }
        XCTAssertFalse(reason.contains("\n"))
    }

    func testSanitizedReasonIsCapped() {
        let reason = LinkFailureClassifier.sanitizedReason(String(repeating: "x", count: 500), limit: 80)
        XCTAssertEqual(reason.count, 80)
        XCTAssertTrue(reason.hasSuffix("…"))
    }

    func testDisplayHostDropsWWWAndToleratesNonURLs() {
        XCTAssertEqual(LinkFailureClassifier.displayHost(for: "https://www.youtube.com/watch?v=abc"), "youtube.com")
        XCTAssertEqual(LinkFailureClassifier.displayHost(for: " https://youtu.be/abc "), "youtu.be")
        XCTAssertEqual(LinkFailureClassifier.displayHost(for: "not a link"), "not a link")
    }
}
