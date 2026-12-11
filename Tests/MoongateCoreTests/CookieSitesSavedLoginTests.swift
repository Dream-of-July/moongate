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
}
