import XCTest
@testable import MoongateCore

/// SEC-COOKIE-001：按站点隔离的 cookie 路由、域过滤、认证判定与旧文件迁移（与 Windows CookieIsolationTests 同构）。
final class CookieSitesTests: XCTestCase {
    private func cookie(domain: String, name: String, value: String = "v") -> HTTPCookie {
        HTTPCookie(properties: [
            .domain: domain,
            .path: "/",
            .name: name,
            .value: value,
            .secure: "TRUE",
        ])!
    }

    func testAccountReadDistinguishesReadFailureFromAbsenceAndKnownStatus() {
        let site = CookieSites.bilibili
        let now = Date(timeIntervalSince1970: 100)
        let ready = NetscapeCookieFile.Record(
            domain: ".bilibili.com", path: "/", isSecure: true,
            expiresEpochSeconds: 200, name: "SESSDATA", value: "fixture"
        )
        let expired = NetscapeCookieFile.Record(
            domain: ".bilibili.com", path: "/", isSecure: true,
            expiresEpochSeconds: 50, name: "SESSDATA", value: "fixture"
        )
        XCTAssertEqual(CookieSites.accountStatus(site, reading: { [] }, now: now), .signedOut)
        XCTAssertEqual(CookieSites.accountStatus(site, reading: {
            throw CocoaError(.fileReadNoSuchFile)
        }, now: now), .signedOut)
        XCTAssertEqual(CookieSites.accountStatus(site, reading: {
            throw CocoaError(.fileReadNoPermission)
        }, now: now), .uncertain)
        XCTAssertEqual(CookieSites.accountStatus(site, reading: {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }, now: now), .uncertain)
        XCTAssertEqual(CookieSites.accountStatus(site, reading: { [ready] }, now: now), .signedIn)
        XCTAssertEqual(CookieSites.accountStatus(site, reading: { [expired] }, now: now), .expired)
    }

    func testForHostMapsKnownHosts() {
        XCTAssertEqual(CookieSites.forHost("www.youtube.com")?.key, "youtube")
        XCTAssertEqual(CookieSites.forHost("youtu.be")?.key, "youtube")
        XCTAssertEqual(CookieSites.forHost("www.bilibili.com")?.key, "bilibili")
        XCTAssertEqual(CookieSites.forHost("b23.tv")?.key, "bilibili")
        XCTAssertNil(CookieSites.forHost("example.com"))
        XCTAssertNil(CookieSites.forHost(""))
    }

    func testDomainAllowedRespectsBoundaries() {
        XCTAssertTrue(CookieSites.domainAllowed(CookieSites.youtube, ".youtube.com"))
        XCTAssertTrue(CookieSites.domainAllowed(CookieSites.youtube, "accounts.google.com"))
        XCTAssertFalse(CookieSites.domainAllowed(CookieSites.youtube, ".bilibili.com"))
        XCTAssertTrue(CookieSites.domainAllowed(CookieSites.bilibili, "passport.bilibili.com"))
        XCTAssertFalse(CookieSites.domainAllowed(CookieSites.bilibili, ".google.com"))
    }

    func testFilterToSiteDropsOtherSiteCookies() {
        let mixed = [
            cookie(domain: ".youtube.com", name: "LOGIN_INFO"),
            cookie(domain: ".google.com", name: "SAPISID"),
            cookie(domain: ".bilibili.com", name: "SESSDATA"),
        ]
        let youtube = CookieSites.filterToSite(mixed, CookieSites.youtube)
        XCTAssertEqual(youtube.count, 2)
        XCTAssertFalse(youtube.contains { $0.domain.contains("bilibili") })

        let bilibili = CookieSites.filterToSite(mixed, CookieSites.bilibili)
        XCTAssertEqual(bilibili.count, 1)
        XCTAssertEqual(bilibili.first?.name, "SESSDATA")
    }

    func testDynamicHostFilteringUsesOnlyRelatedDomains() {
        let mixed = [
            cookie(domain: ".missav.live", name: "cf_clearance"),
            cookie(domain: "cdn.missav.live", name: "cdn"),
            cookie(domain: ".example.com", name: "other"),
        ]

        let filtered = CookieSites.filterToHost(mixed, host: "missav.live")
        XCTAssertEqual(Set(filtered.map(\.name)), ["cf_clearance", "cdn"])
        XCTAssertEqual(CookieSites.dynamicKey(forHost: "https://missav.live/cn/hublk-074"), "site-missav.live")
        XCTAssertTrue(CookieSites.domainMatches(host: "cn.missav.live", cookieDomain: ".missav.live"))
        XCTAssertFalse(CookieSites.domainMatches(host: "missav.live", cookieDomain: ".evilmissav.live"))
    }

    func testNetscapeCookieHeaderFiltersByUrlDomainPathAndScheme() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-header-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("site-missav.live.txt")
        try [
            "# Netscape HTTP Cookie File",
            ".missav.live\tTRUE\t/\tTRUE\t9999999999\tcf_clearance\tok",
            ".missav.live\tTRUE\t/cn\tFALSE\t9999999999\tlang\tzh",
            ".example.com\tTRUE\t/\tFALSE\t9999999999\tother\tbad",
        ].joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)

        let header = NetscapeCookieFile.cookieHeader(
            for: URL(string: "https://missav.live/cn/hublk-074")!,
            from: file
        )
        XCTAssertEqual(header, "lang=zh; cf_clearance=ok")
        XCTAssertNil(NetscapeCookieFile.cookieHeader(
            for: URL(string: "http://missav.live/")!,
            from: file
        ))
    }

    func testContainsAuthCookieRequiresKnownAuthCookieOnAllowedDomain() {
        XCTAssertFalse(CookieSites.containsAuthCookie(
            CookieSites.youtube, [cookie(domain: ".youtube.com", name: "VISITOR_INFO1_LIVE")]))
        XCTAssertTrue(CookieSites.containsAuthCookie(
            CookieSites.youtube, [cookie(domain: ".google.com", name: "SAPISID")]))
        // 认证名对但域不属该站：不算（防跨站误判）。
        XCTAssertFalse(CookieSites.containsAuthCookie(
            CookieSites.bilibili, [cookie(domain: ".google.com", name: "SESSDATA")]))
        XCTAssertTrue(CookieSites.containsAuthCookie(
            CookieSites.bilibili, [cookie(domain: ".bilibili.com", name: "SESSDATA")]))
    }

    func testMigrationSplitsGlobalCookiesAndDeletesGlobal() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacy = dir.appendingPathComponent("cookies.txt")
        let cookieDir = dir.appendingPathComponent("cookies", isDirectory: true)
        let lines = [
            "# Netscape HTTP Cookie File",
            ".youtube.com\tTRUE\t/\tTRUE\t9999999999\tLOGIN_INFO\tx",
            ".google.com\tTRUE\t/\tTRUE\t9999999999\tSAPISID\ty",
            ".bilibili.com\tTRUE\t/\tTRUE\t9999999999\tSESSDATA\tz",
            ".example.com\tTRUE\t/\tFALSE\t0\tirrelevant\tq",
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: legacy, atomically: true, encoding: .utf8)

        CookieMigration.migrateGlobalToPerSite(legacyGlobal: legacy, cookieDirectory: cookieDir)

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let youtube = try String(contentsOf: cookieDir.appendingPathComponent("youtube.txt"), encoding: .utf8)
        XCTAssertTrue(youtube.contains("LOGIN_INFO"))
        XCTAssertTrue(youtube.contains("SAPISID"))
        XCTAssertFalse(youtube.contains("bilibili"))
        let bilibili = try String(contentsOf: cookieDir.appendingPathComponent("bilibili.txt"), encoding: .utf8)
        XCTAssertTrue(bilibili.contains("SESSDATA"))
        XCTAssertFalse(bilibili.contains("youtube"))
    }

    func testMigrationDoesNotOverwriteExistingPerSiteFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-\(UUID().uuidString)", isDirectory: true)
        let cookieDir = dir.appendingPathComponent("cookies", isDirectory: true)
        try FileManager.default.createDirectory(at: cookieDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fresh = cookieDir.appendingPathComponent("youtube.txt")
        try "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t9999999999\tLOGIN_INFO\tfresh\n"
            .write(to: fresh, atomically: true, encoding: .utf8)
        let legacy = dir.appendingPathComponent("cookies.txt")
        try "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t9999999999\tLOGIN_INFO\tstale\n"
            .write(to: legacy, atomically: true, encoding: .utf8)

        CookieMigration.migrateGlobalToPerSite(legacyGlobal: legacy, cookieDirectory: cookieDir)

        let youtube = try String(contentsOf: fresh, encoding: .utf8)
        XCTAssertTrue(youtube.contains("fresh"))
        XCTAssertFalse(youtube.contains("stale"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    // MARK: - 过期 / 会话 cookie（cookieHeader 的时效过滤，安全相关，此前未测）

    /// 已过期的 cookie（expiry <= now）不得进入发往服务器的 Cookie header；
    /// 未过期的正常保留。此前所有 header 测试都用 9999999999（远期），从未走过期分支。
    func testCookieHeaderDropsExpiredCookies() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-expiry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Int(Date().timeIntervalSince1970)
        let file = dir.appendingPathComponent("site-example.com.txt")
        try [
            "# Netscape HTTP Cookie File",
            ".example.com\tTRUE\t/\tTRUE\t\(now - 3600)\texpired\told",   // 1 小时前过期 → 丢弃
            ".example.com\tTRUE\t/\tTRUE\t\(now + 3600)\tfresh\tnew",     // 1 小时后过期 → 保留
        ].joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)

        let header = NetscapeCookieFile.cookieHeader(
            for: URL(string: "https://example.com/")!, from: file
        )
        XCTAssertEqual(header, "fresh=new", "过期 cookie 必须被排除，只发未过期的")
    }

    /// 全部 cookie 都过期时，header 应为 nil（没有可发送的凭证），而不是空串或过期值。
    func testCookieHeaderIsNilWhenAllCookiesExpired() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-allexpired-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Int(Date().timeIntervalSince1970)
        let file = dir.appendingPathComponent("site-example.com.txt")
        try [
            "# Netscape HTTP Cookie File",
            ".example.com\tTRUE\t/\tTRUE\t\(now - 10)\ta\t1",
            ".example.com\tTRUE\t/\tTRUE\t\(now - 10)\tb\t2",
        ].joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)

        XCTAssertNil(NetscapeCookieFile.cookieHeader(
            for: URL(string: "https://example.com/")!, from: file
        ))
    }

    /// 会话 cookie（expiry 字段为 0）视为无过期时间（expiresEpochSeconds = nil），永不因过期被丢。
    func testSessionCookieWithZeroExpiryIsNeverDroppedAsExpired() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("site-example.com.txt")
        try [
            "# Netscape HTTP Cookie File",
            ".example.com\tTRUE\t/\tTRUE\t0\tsession\tkeep",  // expiry 0 = 会话 cookie
        ].joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)

        // read 应把 expiry 0 解析成 nil（无过期时间）。
        let records = try NetscapeCookieFile.read(from: file)
        XCTAssertEqual(records.count, 1)
        XCTAssertNil(records[0].expiresEpochSeconds, "expiry 0 应解析为 nil（会话 cookie，无过期时间）")

        // header 不应因“过期”丢掉会话 cookie。
        let header = NetscapeCookieFile.cookieHeader(
            for: URL(string: "https://example.com/")!, from: file
        )
        XCTAssertEqual(header, "session=keep")
    }

    /// write→read 往返：会话 cookie（isSessionOnly）写出 expiry 0，读回为 nil；
    /// 带过期日期的 cookie 写出正整数，读回原值。
    func testWriteReadRoundTripPreservesExpirySemantics() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-roundtrip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let futureDate = Date(timeIntervalSince1970: 4_000_000_000)
        let persistent = HTTPCookie(properties: [
            .domain: ".example.com", .path: "/", .name: "persist", .value: "1",
            .secure: "TRUE", .expires: futureDate,
        ])!
        let session = HTTPCookie(properties: [
            .domain: ".example.com", .path: "/", .name: "sess", .value: "2",
            .secure: "TRUE",  // 无 .expires → 会话 cookie
        ])!

        let file = dir.appendingPathComponent("site-example.com.txt")
        try NetscapeCookieFile.write(cookies: [persistent, session], to: file)
        let records = try NetscapeCookieFile.read(from: file)

        let byName = Dictionary(uniqueKeysWithValues: records.map { ($0.name, $0) })
        // 持久 cookie 写出正整数 expiry、读回为正（HTTPCookie 可能对远期日期做上限钳制，
        // 故只断言“有正过期时间”而非精确值）；会话 cookie 往返后仍为 nil。
        let persistExpiry = try XCTUnwrap(byName["persist"]?.expiresEpochSeconds)
        XCTAssertGreaterThan(persistExpiry, Int(Date().timeIntervalSince1970),
                             "持久 cookie 往返后应保留一个未来的过期时间")
        XCTAssertNil(byName["sess"]?.expiresEpochSeconds, "会话 cookie 往返后仍应是 nil（无过期）")
    }

    // MARK: - 登录窗判定（exportVerdict）：状态指示与保存共用，绝不依赖原始失败 URL 的 host

    private let verdictNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func cookie(domain: String, name: String, expires: Date) -> HTTPCookie {
        HTTPCookie(properties: [
            .domain: domain,
            .path: "/",
            .name: name,
            .value: "v",
            .secure: "TRUE",
            .expires: expires,
        ])!
    }

    private func verdict(site: String, failedURL: String?, cookies: [HTTPCookie]) -> CookieExportEvaluation {
        CookieSites.exportVerdict(
            site: site,
            failedURL: failedURL.flatMap { URL(string: $0) },
            cookies: cookies,
            now: verdictNow
        )
    }

    /// 回归：已登录 YouTube，但失败链接是 youtu.be 短链（或嵌入域名、无 scheme 链接）时必须可以保存。
    func testSignedInYouTubeIsReadyWhateverTheFailedURLHost() {
        let signedIn = [
            cookie(domain: ".youtube.com", name: "LOGIN_INFO"),
            cookie(domain: ".google.com", name: "SAPISID"),
            cookie(domain: ".youtube.com", name: "VISITOR_INFO1_LIVE"),
            cookie(domain: ".bilibili.com", name: "SESSDATA"),
        ]
        for failedURL in [
            "https://youtu.be/abc",
            "https://www.youtube-nocookie.com/embed/abc",
            "https://www.youtube.com/watch?v=abc",
            "youtu.be/abc",
            nil,
        ] {
            let result = verdict(site: "youtube.com", failedURL: failedURL, cookies: signedIn)
            XCTAssertEqual(result.verdict, .ready, failedURL ?? "nil")
            XCTAssertEqual(result.jarKey, "youtube")
            XCTAssertEqual(result.knownSite?.key, "youtube")
            XCTAssertEqual(result.cookies.count, 3, "只导出 YouTube/Google 域的 cookie")
            XCTAssertFalse(result.cookies.contains { $0.domain.contains("bilibili") })
        }
    }

    /// 站点标识本身是短链 host（旧数据或兜底分支）时，也要归到 YouTube 的 jar。
    func testShortLinkSiteIdentifierResolvesToKnownSite() {
        let signedIn = [cookie(domain: ".google.com", name: "SID")]
        let result = verdict(site: "youtu.be", failedURL: "https://youtu.be/abc", cookies: signedIn)
        XCTAssertEqual(result.verdict, .ready)
        XCTAssertEqual(result.jarKey, "youtube")

        XCTAssertEqual(
            CookieSites.loginSiteIdentifier(site: "youtu.be", failedURL: nil), "youtube.com")
        XCTAssertEqual(
            CookieSites.loginSiteIdentifier(site: "b23.tv", failedURL: URL(string: "https://b23.tv/x")), "bilibili.com")
        XCTAssertEqual(
            CookieSites.loginSiteIdentifier(site: "www.youtube.com", failedURL: nil), "youtube.com")
        XCTAssertEqual(
            CookieSites.loginSiteIdentifier(site: "missav.live", failedURL: URL(string: "https://missav.live/a")),
            "missav.live")
    }

    /// 只有匿名访客 cookie 不算登录：指示不能显示「已登录」，也不能写 jar。
    func testAnonymousYouTubeCookiesAreSignedOut() {
        let anonymous = [
            cookie(domain: ".youtube.com", name: "VISITOR_INFO1_LIVE"),
            cookie(domain: ".youtube.com", name: "PREF"),
            cookie(domain: ".youtube.com", name: "YSC"),
            cookie(domain: ".google.com", name: "NID"),
        ]
        let result = verdict(site: "youtube.com", failedURL: "https://www.youtube.com/watch?v=abc", cookies: anonymous)
        XCTAssertEqual(result.verdict, .signedOut)
        XCTAssertFalse(result.cookies.isEmpty)
        XCTAssertFalse(CookieSites.containsAuthCookie(CookieSites.youtube, result.cookies))
    }

    func testExpiredAuthCookieIsSignedOut() {
        let cookies = [
            cookie(domain: ".google.com", name: "SID", expires: verdictNow.addingTimeInterval(-3600)),
            cookie(domain: ".youtube.com", name: "PREF", expires: verdictNow.addingTimeInterval(3600)),
        ]
        let result = verdict(site: "youtube.com", failedURL: "https://youtu.be/abc", cookies: cookies)
        XCTAssertEqual(result.verdict, .signedOut)
        XCTAssertEqual(result.cookies.map(\.name), ["PREF"], "过期 cookie 不进入导出集合")
    }

    func testUnexpiredAndSessionAuthCookiesAreReady() {
        let persistent = [cookie(domain: ".google.com", name: "SID", expires: verdictNow.addingTimeInterval(3600))]
        XCTAssertEqual(verdict(site: "youtube.com", failedURL: nil, cookies: persistent).verdict, .ready)
        // 会话 cookie（无过期时间）同样有效。
        let session = [cookie(domain: ".youtube.com", name: "LOGIN_INFO")]
        XCTAssertEqual(verdict(site: "youtube.com", failedURL: nil, cookies: session).verdict, .ready)
    }

    func testNoCookiesIsEmpty() {
        XCTAssertEqual(verdict(site: "youtube.com", failedURL: "https://youtu.be/abc", cookies: []).verdict, .empty)
        // 只有别的站点的 cookie，对本站点来说同样是空。
        let other = [cookie(domain: ".bilibili.com", name: "SESSDATA")]
        XCTAssertEqual(verdict(site: "youtube.com", failedURL: nil, cookies: other).verdict, .empty)
        XCTAssertEqual(verdict(site: "example.com", failedURL: "https://example.com/v", cookies: other).verdict, .empty)
    }

    func testBilibiliSessionIsReadyForShortLinks() {
        let cookies = [
            cookie(domain: ".bilibili.com", name: "SESSDATA"),
            cookie(domain: ".bilibili.com", name: "buvid3"),
            cookie(domain: ".google.com", name: "SID"),
        ]
        let result = verdict(site: "bilibili.com", failedURL: "https://b23.tv/x", cookies: cookies)
        XCTAssertEqual(result.verdict, .ready)
        XCTAssertEqual(result.jarKey, "bilibili")
        XCTAssertEqual(Set(result.cookies.map(\.name)), ["SESSDATA", "buvid3"])

        let anonymous = [cookie(domain: ".bilibili.com", name: "buvid3")]
        XCTAssertEqual(verdict(site: "bilibili.com", failedURL: "https://b23.tv/x", cookies: anonymous).verdict, .signedOut)
    }

    /// 未注册站点：无法判断是否登录，只要该 host（站点 host 或失败 URL host）有 cookie 就可保存。
    func testUnknownHostIsReadyWhenItHasCookiesForThatHost() {
        let cookies = [
            cookie(domain: ".missav.live", name: "cf_clearance"),
            cookie(domain: ".example.com", name: "other"),
        ]
        let result = verdict(site: "missav.live", failedURL: "https://cn.missav.live/hublk-074", cookies: cookies)
        XCTAssertEqual(result.verdict, .ready)
        XCTAssertNil(result.knownSite)
        XCTAssertEqual(result.jarKey, "site-missav.live")
        XCTAssertEqual(result.cookies.map(\.name), ["cf_clearance"])

        // cookie 只落在失败 URL 的 host 上（站点标识是另一个 host）也算。
        let onFailedHost = [cookie(domain: "cdn.example.org", name: "token")]
        let viaFailedURL = verdict(site: "example.net", failedURL: "https://cdn.example.org/v/1", cookies: onFailedHost)
        XCTAssertEqual(viaFailedURL.verdict, .ready)
        XCTAssertEqual(viaFailedURL.cookies.map(\.name), ["token"])
    }

    func testHostParsingAcceptsSchemelessURLs() {
        XCTAssertEqual(CookieSites.host(ofURLString: "https://WWW.YouTube.com/watch?v=1"), "www.youtube.com")
        XCTAssertEqual(CookieSites.host(ofURLString: "youtu.be/abc"), "youtu.be")
        XCTAssertEqual(CookieSites.host(of: URL(string: "b23.tv/x")), "b23.tv")
        XCTAssertNil(CookieSites.host(ofURLString: "   "))
        XCTAssertNil(CookieSites.host(of: nil))
    }

    /// 登录窗用它判断「网页会话是否就是已保存的那个」：相同则不自动关闭，不同（新登录/换账号）才自动保存。
    func testAuthSignatureMatchesSavedJarOnlyForSameSession() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-signature-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = [
            cookie(domain: ".google.com", name: "SID", value: "account-a"),
            cookie(domain: ".youtube.com", name: "PREF", value: "rotates"),
        ]
        let file = dir.appendingPathComponent("youtube.txt")
        try NetscapeCookieFile.write(cookies: session, to: file)
        let saved = CookieSites.authSignature(CookieSites.youtube, records: try NetscapeCookieFile.read(from: file))

        XCTAssertFalse(saved.isEmpty)
        XCTAssertEqual(CookieSites.authSignature(CookieSites.youtube, cookies: session), saved)
        // 非认证 cookie 变化不影响指纹。
        let rotated = [
            cookie(domain: ".google.com", name: "SID", value: "account-a"),
            cookie(domain: ".youtube.com", name: "PREF", value: "changed"),
        ]
        XCTAssertEqual(CookieSites.authSignature(CookieSites.youtube, cookies: rotated), saved)
        // 换了账号：指纹不同。
        let otherAccount = [cookie(domain: ".google.com", name: "SID", value: "account-b")]
        XCTAssertNotEqual(CookieSites.authSignature(CookieSites.youtube, cookies: otherAccount), saved)
        XCTAssertTrue(CookieSites.authSignature(CookieSites.youtube, cookies: []).isEmpty)
    }

    // MARK: - Netscape 域范围、HttpOnly 行与原子写入

    func testCookieHeaderHonorsNetscapeDomainScope() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-scope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("cookies.txt")
        let cases: [(domain: String, includeSubdomains: String, host: String, expected: String?)] = [
            ("example.test", "FALSE", "example.test", "scope=fixture"),
            ("example.test", "FALSE", "www.example.test", nil),
            (".example.test", "FALSE", "www.example.test", nil),
            ("example.test", "TRUE", "www.example.test", "scope=fixture"),
            (".example.test", "TRUE", "example.test", "scope=fixture"),
            (".private.example.test", "TRUE", "example.test", nil),
            ("private.example.test", "FALSE", "example.test", nil),
            (".example.test", "TRUE", "otherexample.test", nil),
            ("example.test", "invalid", "www.example.test", nil),
        ]
        for item in cases {
            try "\(item.domain)\t\(item.includeSubdomains)\t/\tFALSE\t0\tscope\tfixture\n"
                .write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(
                NetscapeCookieFile.cookieHeader(for: URL(string: "https://\(item.host)/")!, from: file),
                item.expected,
                "domain=\(item.domain), includeSubdomains=\(item.includeSubdomains), host=\(item.host)"
            )
        }
    }

    func testReadAndCookieHeaderKeepHttpOnlyRows() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-httponly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("cookies.txt")
        try [
            "# Netscape HTTP Cookie File",
            "# ordinary comment",
            "#HttpOnly_\tTRUE\t/\tTRUE\t0\tmalformed\tfixture",
            "#HttpOnly_.example.test\tTRUE\t/\tTRUE\t0\thttp_only\tfixture",
        ].joined(separator: "\r\n").appending("\r\n").write(to: file, atomically: true, encoding: .utf8)

        let records = try NetscapeCookieFile.read(from: file)
        XCTAssertEqual(records.map(\.name), ["http_only"])
        XCTAssertEqual(records.first?.domain, ".example.test")
        XCTAssertEqual(
            NetscapeCookieFile.cookieHeader(for: URL(string: "https://www.example.test/")!, from: file),
            "http_only=fixture"
        )
        XCTAssertNil(NetscapeCookieFile.cookieHeader(for: URL(string: "http://example.test/")!, from: file))
    }

    func testWritePreservesHostOnlyAndDomainCookieScope() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-export-scope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("cookies.txt")
        try NetscapeCookieFile.write(cookies: [
            cookie(domain: "example.test", name: "host_only", value: "fixture"),
            cookie(domain: ".example.test", name: "domain_wide", value: "fixture"),
        ], to: file)

        XCTAssertEqual(
            NetscapeCookieFile.cookieHeader(for: URL(string: "https://www.example.test/")!, from: file),
            "domain_wide=fixture"
        )
    }

    func testMigrationKeepsHttpOnlyRowsAndTheirHostScope() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cookie-migrate-httponly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacy = dir.appendingPathComponent("cookies.txt")
        let cookieDir = dir.appendingPathComponent("cookies", isDirectory: true)
        let line = "#HttpOnly_.youtube.com\tFALSE\t/\tTRUE\t0\tmigration_scope\tfixture"
        try (line + "\r\n").write(to: legacy, atomically: true, encoding: .utf8)

        CookieMigration.migrateGlobalToPerSite(legacyGlobal: legacy, cookieDirectory: cookieDir)

        let target = cookieDir.appendingPathComponent("youtube.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(
            NetscapeCookieFile.cookieHeader(for: URL(string: "https://youtube.com/")!, from: target),
            "migration_scope=fixture"
        )
        XCTAssertNil(NetscapeCookieFile.cookieHeader(for: URL(string: "https://www.youtube.com/")!, from: target))
        XCTAssertTrue((try String(contentsOf: target, encoding: .utf8)).contains(line))
    }

    func testMigrationPreservesLegacyWhenDirectoryCreationFailsAndCanRetry() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("moongate-cookie-migrate-retry-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let legacy = dir.appendingPathComponent("cookies.txt")
        let cookieDir = dir.appendingPathComponent("cookies")
        let original = "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tmigration\tfixture\n"
        try original.write(to: legacy, atomically: true, encoding: .utf8)
        try "directory blocker".write(to: cookieDir, atomically: true, encoding: .utf8)

        CookieMigration.migrateGlobalToPerSite(legacyGlobal: legacy, cookieDirectory: cookieDir)

        XCTAssertEqual(try? String(contentsOf: legacy, encoding: .utf8), original)
        XCTAssertEqual(try String(contentsOf: cookieDir, encoding: .utf8), "directory blocker")
        try fm.removeItem(at: cookieDir)
        CookieMigration.migrateGlobalToPerSite(legacyGlobal: legacy, cookieDirectory: cookieDir)

        XCTAssertFalse(fm.fileExists(atPath: legacy.path))
        XCTAssertEqual(
            NetscapeCookieFile.cookieHeader(
                for: URL(string: "https://youtube.com/")!,
                from: cookieDir.appendingPathComponent("youtube.txt")
            ),
            "migration=fixture"
        )
    }

    func testWriteFailurePreservesExistingTargetAndCleansTemporaryFile() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("moongate-cookie-write-failure-\(UUID().uuidString)", isDirectory: true)
        let target = dir.appendingPathComponent("cookies.txt", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let marker = target.appendingPathComponent("existing.txt")
        try "existing target".write(to: marker, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try NetscapeCookieFile.write(
            cookies: [cookie(domain: "example.test", name: "replacement", value: "fixture")], to: target
        ))

        XCTAssertEqual(try? String(contentsOf: marker, encoding: .utf8), "existing target")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["cookies.txt"])
    }

    func testWriteAtomicallyReplacesTargetWithoutChangingExistingHardLink() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("moongate-cookie-write-atomic-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let target = dir.appendingPathComponent("cookies.txt")
        let previous = dir.appendingPathComponent("previous.txt")
        try "previous jar".write(to: target, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        try fm.linkItem(at: target, to: previous)

        try NetscapeCookieFile.write(
            cookies: [cookie(domain: "example.test", name: "replacement", value: "fixture")], to: target
        )

        XCTAssertEqual(try String(contentsOf: previous, encoding: .utf8), "previous jar")
        XCTAssertEqual(
            NetscapeCookieFile.cookieHeader(for: URL(string: "https://example.test/")!, from: target),
            "replacement=fixture"
        )
        let permissions = try XCTUnwrap(fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue & 0o777, 0o600)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: dir.path)), ["cookies.txt", "previous.txt"])
    }
}
