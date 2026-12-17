import XCTest
@testable import MoongateCore

/// 设置里「已登录 / 未登录」的判定：只看已保存 cookie 的域、名字和有效期，不读取也不展示取值。
final class CookieSitesSavedLoginTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(
        domain: String,
        name: String,
        expires: Int? = 1_900_000_000
    ) -> NetscapeCookieFile.Record {
        NetscapeCookieFile.Record(
            domain: domain,
            path: "/",
            isSecure: true,
            expiresEpochSeconds: expires,
            name: name,
            value: "v"
        )
    }

    func testNoSavedCookiesMeansNotSignedIn() {
        XCTAssertEqual(CookieSites.savedLoginVerdict(CookieSites.youtube, records: [], now: now), .empty)
    }

    func testAuthCookieInAllowedDomainMeansSignedIn() {
        let records = [
            record(domain: ".youtube.com", name: "PREF"),
            record(domain: ".google.com", name: "SAPISID"),
        ]
        XCTAssertEqual(CookieSites.savedLoginVerdict(CookieSites.youtube, records: records, now: now), .ready)
        XCTAssertEqual(
            CookieSites.savedLoginVerdict(
                CookieSites.bilibili,
                records: [record(domain: ".bilibili.com", name: "SESSDATA")],
                now: now
            ),
            .ready
        )
    }

    func testOnlyNonAuthCookiesMeansSignedOut() {
        let records = [record(domain: ".youtube.com", name: "PREF")]
        XCTAssertEqual(CookieSites.savedLoginVerdict(CookieSites.youtube, records: records, now: now), .signedOut)
    }

    func testExpiredAuthCookieDoesNotCountAsSignedIn() {
        let expired = [record(domain: ".bilibili.com", name: "SESSDATA", expires: 1_700_000_000)]
        XCTAssertEqual(CookieSites.savedLoginVerdict(CookieSites.bilibili, records: expired, now: now), .empty)

        let mixed = expired + [record(domain: ".bilibili.com", name: "buvid3")]
        XCTAssertEqual(CookieSites.savedLoginVerdict(CookieSites.bilibili, records: mixed, now: now), .signedOut)
    }

    func testSessionCookieWithoutExpiryStillCounts() {
        let records = [record(domain: ".bilibili.com", name: "SESSDATA", expires: nil)]
        XCTAssertEqual(CookieSites.savedLoginVerdict(CookieSites.bilibili, records: records, now: now), .ready)
    }

    func testAnotherSitesAuthCookieIsIgnored() {
        let records = [record(domain: ".bilibili.com", name: "SESSDATA")]
        XCTAssertEqual(CookieSites.savedLoginVerdict(CookieSites.youtube, records: records, now: now), .empty)
        // 名字对但域不属于这个站点，同样不算。
        let foreign = [record(domain: ".example.com", name: "SESSDATA")]
        XCTAssertEqual(CookieSites.savedLoginVerdict(CookieSites.bilibili, records: foreign, now: now), .empty)
    }

    func testAccountsOnlyListCanonicalKeysAndNeverAssumeAuthentication() throws {
        let list = CookieSites.accountSites(savedKeys: [
            "site-z.example", "site-a.example", "site-../other", "site-", "site-..", "site-www.youtube.com", "other"
        ])
        XCTAssertEqual(list.map(\.key), ["youtube", "bilibili", "site-a.example", "site-z.example"])
        let site = try XCTUnwrap(list.last)
        let live = record(domain: ".z.example", name: "visitor")
        let past = record(domain: ".z.example", name: "visitor", expires: 1)
        XCTAssertEqual(CookieSites.accountStatus(site, records: [live, past], now: now), .uncertain)
        XCTAssertEqual(CookieSites.accountStatus(site, records: [past], now: now), .expired)
        XCTAssertEqual(CookieSites.accountStatus(site, records: [], now: now), .uncertain)
        let auth = record(domain: ".youtube.com", name: "SID", expires: 1)
        XCTAssertEqual(CookieSites.accountStatus(CookieSites.youtube, records: [auth], now: now), .expired)
        XCTAssertEqual(CookieSites.accountStatus(CookieSites.youtube, records: [live], now: now), .signedOut)
        XCTAssertEqual(CookieSites.accountStatus(CookieSites.youtube, records: [record(domain: ".youtube.com", name: "SID")], now: now), .signedIn)
    }

    func testWebLoginRequiresAHostAndNeverUsesSubstringAliases() {
        XCTAssertEqual(CookieSites.loginURL(" News.Example/sign-in ")?.host?.lowercased(), "news.example")
        for invalid in ["file:///tmp/test", "javascript:alert(1)", "//site.example", "https://user:pass@site.example", "bad..example", "data:foo", "https://"] {
            XCTAssertNil(CookieSites.loginURL(invalid))
        }
        XCTAssertNil(CookieSites.forLoginSite("notyoutube.example"))
        XCTAssertNil(CookieSites.forLoginSite("bilibili.com.example"))
        XCTAssertEqual(CookieSites.forLoginSite("m.youtube.com")?.key, "youtube")
    }

    func testTemporaryLoginCanBeListedAndRemovedInIsolation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        func cookie(_ domain: String, _ value: String = "v") throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [.domain: domain, .path: "/", .name: "visitor", .value: value]))
        }
        let mine = try cookie("video.demo.example")
        let parent = try cookie(".demo.example")
        let sibling = try cookie("chat.demo.example")
        let input = [mine, parent, sibling]
        for host in ["video.demo.example", "chat.demo.example"] {
            let result = CookieSites.exportVerdict(site: host, failedURL: nil, cookies: input)
            let key = try XCTUnwrap(result.jarKey)
            try NetscapeCookieFile.write(cookies: result.cookies, to: dir.appendingPathComponent(key + ".txt"))
        }
        func list() throws -> [CookieSite] {
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            return CookieSites.accountSites(savedKeys: Set(files.map { $0.deletingPathExtension().lastPathComponent }))
        }
        let site = try XCTUnwrap(list().last)
        XCTAssertEqual(site.loginSite, "video.demo.example")
        let file = dir.appendingPathComponent(site.key + ".txt")
        let records = try NetscapeCookieFile.read(from: file)
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(CookieSites.belongsToLogin(mine, site: site, saved: records))
        XCTAssertTrue(CookieSites.belongsToLogin(parent, site: site, saved: records))
        XCTAssertFalse(CookieSites.belongsToLogin(sibling, site: site, saved: records))
        XCTAssertFalse(CookieSites.belongsToLogin(try cookie(".demo.example", "new"), site: site, saved: records))
        NetscapeCookieFile.clear(at: file)
        XCTAssertEqual(try list().map(\.key), ["youtube", "bilibili", "site-chat.demo.example"])
    }
}
