import XCTest
@testable import MoongateCore

/// 验证「需要登录/验证导致失败」会被识别为 .siteCookieRequired（failed 页据此打开原网页捕获 Cookie）。
final class LoginDetectionTests: XCTestCase {

    private func isSiteCookieRequired(_ error: MoongateError?) -> Bool {
        if case .siteCookieRequired = error { return true }
        return false
    }

    func testYouTubeSignInPromptIsRecognizedAsLoginIssue() {
        let error = YtDlpEngine._testLoginRequired(
            stderr: "ERROR: [youtube] abc: Sign in to confirm you're not a bot.",
            url: "https://www.youtube.com/watch?v=abc"
        )
        switch error {
        case .siteCookieRequired(let site, let url, let reason):
            XCTAssertEqual(site, "youtube.com")
            XCTAssertEqual(url, "https://www.youtube.com/watch?v=abc")
            XCTAssertTrue(reason.contains("YouTube"))
        default:
            XCTFail("YouTube Sign in 提示应被识别为站点验证，实际：\(String(describing: error))")
        }
    }

    /// 站点从 URL host 推导：短链与嵌入域名归到同一个 youtube.com 站点（与下载时读取的 jar 一致），
    /// 不再对任何 host 一律硬编码 youtube.com。
    func testSignInPromptDerivesSiteFromURLHost() {
        let stderr = "ERROR: [youtube] abc: Sign in to confirm you're not a bot. Use --cookies-from-browser or --cookies for the authentication."
        for url in ["https://youtu.be/abc", "https://www.youtube-nocookie.com/embed/abc", "youtu.be/abc"] {
            let error = YtDlpEngine._testLoginRequired(stderr: stderr, url: url, hasCookies: false)
            if case .siteCookieRequired(let site, let failedURL, _) = error {
                XCTAssertEqual(site, "youtube.com", url)
                XCTAssertEqual(failedURL, url)
            } else {
                XCTFail("应识别为需要登录：\(url)")
            }
        }

        let embedded = YtDlpEngine._testLoginRequired(
            stderr: stderr, url: "https://www.example.com/post/1", hasCookies: false)
        if case .siteCookieRequired(let site, _, _) = embedded {
            XCTAssertEqual(site, "example.com", "非 YouTube 页面用页面自己的 host，下载时读的也是这个 host 的 jar")
        } else {
            XCTFail("应识别为需要登录")
        }

        let ageGate = YtDlpEngine._testLoginRequired(
            stderr: "ERROR: [youtube] abc: Sign in to confirm your age. This video may be inappropriate for some users.",
            url: "https://www.youtube.com/watch?v=abc", hasCookies: true)
        XCTAssertTrue(isSiteCookieRequired(ageGate))
    }

    func testGenericFallbackUsesCanonicalSiteForShortLinks() {
        let error = YtDlpEngine._testLoginRequired(
            stderr: "ERROR: [BiliBili] BV1: This video is only available for registered users. Use --cookies-from-browser or --cookies for the authentication.",
            url: "https://b23.tv/abc",
            hasCookies: true
        )
        if case .siteCookieRequired(let site, _, _) = error {
            XCTAssertEqual(site, "bilibili.com")
        } else {
            XCTFail("应识别为需要登录")
        }
    }

    func testRealLoginRequiredMessagesAreStillRecognized() {
        for stderr in [
            "ERROR: [vimeo] 1: This video is only available for registered users. Use --cookies-from-browser or --cookies for the authentication.",
            "ERROR: [patreon] 1: This content is members-only",
            "ERROR: [x] 1: Login required",
            "ERROR: [x] 1: You need to log in to view this video",
            "ERROR: [x] 1: This video requires login",
            "ERROR: [x] 1: Please sign in to watch this video",
            "ERROR: [youtube] abc: Private video. Sign in if you've been granted access to this video",
            "ERROR: [x] 1: Cookies are required to download this video",
            "ERROR: [x] 1: Authentication required",
            "ERROR: [x] 1: 需要登录才能观看",
            "ERROR: [x] 1: 请先登录",
            "ERROR: [x] 1: 该视频为会员专享内容",
        ] {
            let error = YtDlpEngine._testLoginRequired(stderr: stderr, url: "https://example.com/v/1", hasCookies: false)
            XCTAssertTrue(isSiteCookieRequired(error), stderr)
        }
    }

    /// 兜底规则不能把普通错误改判成「需要登录」（旧规则里裸的 premium / sign in / 会员 / 付费 / authenticat 会误伤）。
    func testOrdinaryErrorsAreNotMisclassifiedAsLoginRequired() {
        for stderr in [
            "WARNING: [youtube] Skipping premium formats\nERROR: Requested format is not available",
            "ERROR: [x] 1: Unable to extract signing key",
            "ERROR: Unable to download webpage: HTTP Error 407: Proxy Authentication Required",
            "ERROR: [x] 1: Failed to authenticate request signature; please report this issue",
            "ERROR: [x] 1: 该视频已被删除（会员数 1000）",
            "ERROR: [x] 1: 付费墙检测失败：网络超时",
            "ERROR: unable to download video data: HTTP Error 404: Not Found",
            "ERROR: ffmpeg not found. Please install or provide the path using --ffmpeg-location",
        ] {
            let error = YtDlpEngine._testLoginRequired(stderr: stderr, url: "https://example.com/v/1", hasCookies: false)
            XCTAssertFalse(isSiteCookieRequired(error), stderr)
        }
    }

    func testBilibiliMemberOnlyVideoNeedsLogin() {
        let error = YtDlpEngine._testLoginRequired(
            stderr: "ERROR: [BiliBili] BV1: 该视频需要登录大会员账号才能观看",
            url: "https://www.bilibili.com/video/BV1"
        )
        XCTAssertTrue(isSiteCookieRequired(error))
        if case .siteCookieRequired(let site, let url, _) = error {
            XCTAssertEqual(site, "bilibili.com")
            XCTAssertEqual(url, "https://www.bilibili.com/video/BV1")
        }
    }

    func testGenericNeedLoginEnglishMessageNeedsLogin() {
        let error = YtDlpEngine._testLoginRequired(
            stderr: "ERROR: This video requires login. Use --cookies to provide account cookies.",
            url: "https://example.com/v/1"
        )
        XCTAssertTrue(isSiteCookieRequired(error))
    }

    func testGenericWebpage404OffersSiteCookieVerification() {
        let error = YtDlpEngine._testLoginRequired(
            stderr: "ERROR: [generic] Unable to download webpage: HTTP Error 404: Not Found (caused by <HTTPError 404: Not Found>)",
            url: "https://missav.live/cn/hublk-074"
        )
        if case .siteCookieRequired(let site, let url, let reason) = error {
            XCTAssertEqual(site, "missav.live")
            XCTAssertEqual(url, "https://missav.live/cn/hublk-074")
            XCTAssertEqual(reason, CoreL10n.text(
                en: "The site didn’t return the real video page. Open the page here, finish any verification, then try again.",
                zhHans: "网站没有返回真正的视频页面。请在这里打开页面，完成浏览器验证后再试。",
                zhHant: "網站沒有回傳真正的影片頁面。請在這裡打開頁面，完成瀏覽器驗證後再試。"
            ))
        } else {
            XCTFail("generic webpage 404 should offer site cookie verification, actual: \(String(describing: error))")
        }
    }

    func testBilibili412WithoutSavedCookiesPromptsLogin() {
        // B 站首次未登录直接贴链接时常以 412 表现，用户需要的是登录引导/WebView。
        let stderr = "ERROR: [BiliBili] BV1: Unable to download JSON metadata: HTTP Error 412: Precondition Failed"
        let loginError = YtDlpEngine._testLoginRequired(
            stderr: stderr,
            url: "https://www.bilibili.com/video/BV1",
            hasCookies: false
        )
        XCTAssertTrue(isSiteCookieRequired(loginError))
        if case .siteCookieRequired(let site, _, _) = loginError {
            XCTAssertEqual(site, "bilibili.com")
        }
    }

    func testBilibiliChargingExclusiveVideoNeedsLogin() {
        // 充电专属：yt-dlp 报 87007/87008 或含「充电」，需登录有权限账号。
        for stderr in [
            "ERROR: [BiliBili] BV1: 87007: 该视频为充电专属视频",
            "ERROR: [BiliBili] BV1: 充电专属内容，无法下载",
        ] {
            let error = YtDlpEngine._testLoginRequired(
                stderr: stderr,
                url: "https://www.bilibili.com/video/BV1",
                hasCookies: false
            )
            XCTAssertTrue(isSiteCookieRequired(error), stderr)
            if case .siteCookieRequired(let site, _, _) = error {
                XCTAssertEqual(site, "bilibili.com")
            }
        }
    }

    func testBilibili403WithoutCookiesPromptsLogin() {
        // 未登录时 B 站 403 多为需要会话才能取流，引导登录。
        let error = YtDlpEngine._testLoginRequired(
            stderr: "ERROR: unable to download video data: HTTP Error 403: Forbidden",
            url: "https://www.bilibili.com/video/BV1",
            hasCookies: false
        )
        XCTAssertTrue(isSiteCookieRequired(error))
        if case .siteCookieRequired(let site, _, _) = error {
            XCTAssertEqual(site, "bilibili.com")
        }
    }

    func testBilibili403WithCookiesDoesNotForceLogin() {
        // 已登录时 403 多为防盗链/地区限制，不再强制引导登录（保留通用文案）。
        let error = YtDlpEngine._testLoginRequired(
            stderr: "ERROR: unable to download video data: HTTP Error 403: Forbidden",
            url: "https://www.bilibili.com/video/BV1",
            hasCookies: true
        )
        XCTAssertFalse(isSiteCookieRequired(error))
    }

    func testBilibili412WithSavedCookiesKeepsRiskControlHint() throws {
        let stderr = "ERROR: [BiliBili] BV1: Unable to download JSON metadata: HTTP Error 412: Precondition Failed"
        let loginError = YtDlpEngine._testLoginRequired(
            stderr: stderr,
            url: "https://www.bilibili.com/video/BV1",
            hasCookies: true
        )
        XCTAssertFalse(isSiteCookieRequired(loginError))

        let riskMessage = try XCTUnwrap(YtDlpEngine._testRiskControlMessage(stderr: stderr, host: "www.bilibili.com"))
        XCTAssertTrue(riskMessage.hasPrefix(CoreL10n.text(
            en: "Bilibili is refusing requests for now (412)",
            zhHans: "哔哩哔哩暂时拒绝了请求（412）",
            zhHant: "嗶哩嗶哩暫時拒絕了請求（412）"
        )), riskMessage)
        XCTAssertTrue(riskMessage.contains("10–30"), riskMessage)
    }

    func testPlainNetworkErrorIsNeitherLoginNorRisk() {
        let stderr = "ERROR: Unable to download webpage: <urlopen error timed out>"
        XCTAssertFalse(isSiteCookieRequired(YtDlpEngine._testLoginRequired(stderr: stderr, url: "https://www.bilibili.com/video/BV1")))
        XCTAssertNil(YtDlpEngine._testRiskControlMessage(stderr: stderr, host: "www.bilibili.com"))
    }

    func testPageSnifferRecognizesCloudflareChallenge() {
        XCTAssertTrue(PageSniffer._testIsCloudflareChallenge(statusCode: 403, headerValue: "challenge"))
        XCTAssertTrue(PageSniffer._testIsCloudflareChallenge(statusCode: 503, headerValue: "Challenge"))
        XCTAssertFalse(PageSniffer._testIsCloudflareChallenge(statusCode: 403, headerValue: nil))
        XCTAssertFalse(PageSniffer._testIsCloudflareChallenge(statusCode: 500, headerValue: "challenge"))
        XCTAssertTrue(PageSniffer.cloudflareChallengeMessage.contains("Cloudflare"))

        let error = PageSniffer._testCloudflareChallengeError(for: URL(string: "https://missav.live/cn/hublk-074")!)
        if case .siteCookieRequired(let site, let url, let reason) = error {
            XCTAssertEqual(site, "missav.live")
            XCTAssertEqual(url, "https://missav.live/cn/hublk-074")
            XCTAssertTrue(reason.contains("Cloudflare"))
        } else {
            XCTFail("Cloudflare challenge should map to siteCookieRequired")
        }
    }

    func testDynamicCookieFileUsesHostScopedJar() {
        let known = YtDlpEngine._testCookieFile(for: "https://www.youtube.com/watch?v=abc")
        XCTAssertEqual(known?.lastPathComponent, "youtube.txt")

        let dynamic = YtDlpEngine._testCookieFile(for: "https://missav.live/cn/hublk-074")
        XCTAssertEqual(dynamic?.lastPathComponent, "site-missav.live.txt")
    }

    func testNativeExtractorHostsIncludeShortVideoSites() {
        for host in [
            "www.tiktok.com",
            "vt.tiktok.com",
            "v.douyin.com",
            "www.douyin.com",
            "www.xiaohongshu.com",
            "xhslink.com",
        ] {
            XCTAssertTrue(YtDlpEngine._testIsNativeExtractorHost(host), host)
        }
        XCTAssertFalse(YtDlpEngine._testIsNativeExtractorHost("example.com"))
    }
}
