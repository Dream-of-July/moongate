import Foundation

// MARK: - 按站点隔离的 cookie

/// 一个受支持登录站点的 cookie 隔离定义：决定哪些域的 cookie 属于该站点、
/// 哪些 host 的下载该用该站点的 cookie jar、以及哪些 cookie 名代表真正已登录。
/// 与 Windows 端 CookieSite 同构。
public struct CookieSite: Sendable {
    /// 站点标识，同时是 cookie 文件名（cookies/<key>.txt）。
    public let key: String
    /// 下载 URL 的 host 命中这些域时使用本 jar（精确或子域匹配）。
    public let hosts: [String]
    /// 导出时只保留属于这些域的 cookie，避免把其它站点的会话一并导出。
    public let allowedCookieDomains: [String]
    /// 判定「真正已登录」的认证 cookie 名（出现其一即视为已登录）。
    public let authCookieNames: [String]

    /// 登录流程里使用的站点标识（如 "youtube.com"）：错误、登录窗与队列重试都用这同一个值。
    public var loginSite: String { hosts.first ?? key }
}

/// 登录窗里「现在能不能把网页会话交给下载器」的判定结果。
public enum CookieExportVerdict: Equatable, Sendable {
    /// 已登录（已知站点）或已有可用的站点 cookie（未注册站点）：可以保存并重试。
    case ready
    /// 站点有 cookie，但只是匿名访客 cookie，没有任何有效的认证 cookie。
    case signedOut
    /// 该站点还没有任何 cookie。
    case empty
}

/// `CookieSites.exportVerdict` 的完整结果：判定、应写入 jar 的 cookie、以及 jar 的文件 key。
public struct CookieExportEvaluation {
    public let verdict: CookieExportVerdict
    /// 未过期且属于该站点的 cookie；只有 verdict == .ready 时才应写入 jar。
    public let cookies: [HTTPCookie]
    /// cookies/<jarKey>.txt；与 yt-dlp 下载时按 URL host 选中的 jar 一致。
    public let jarKey: String?
    /// 命中的已注册站点；未注册站点为 nil（此时无法判断「是否真正登录」）。
    public let knownSite: CookieSite?
}

/// 受支持站点的 cookie 隔离注册表与匹配工具（纯逻辑，便于测试）。
public enum CookieSites {
    public static let youtube = CookieSite(
        key: "youtube",
        hosts: ["youtube.com", "youtu.be", "youtube-nocookie.com"],
        // YouTube 认证 cookie 实际落在 .google.com / .youtube.com；accounts.google.com 由 google.com 覆盖。
        allowedCookieDomains: ["youtube.com", "google.com"],
        authCookieNames: [
            "SID", "SSID", "HSID", "APISID", "SAPISID",
            "__Secure-1PSID", "__Secure-3PSID", "__Secure-1PAPISID", "__Secure-3PAPISID",
            "LOGIN_INFO",
        ]
    )

    public static let bilibili = CookieSite(
        key: "bilibili",
        hosts: ["bilibili.com", "b23.tv"],
        // passport.bilibili.com 等子域由 bilibili.com 覆盖。
        allowedCookieDomains: ["bilibili.com"],
        authCookieNames: ["SESSDATA", "DedeUserID", "bili_jct"]
    )

    public static let all = [youtube, bilibili]

    /// 未注册站点的动态 cookie key。设置页从文件名还原站点。
    public static func dynamicKey(forHost host: String) -> String? {
        let normalized = normalizedHost(host)
        guard !normalized.isEmpty else { return nil }
        let safe = normalized.map { ch -> Character in
            if ch.isLetter || ch.isNumber || ch == "." || ch == "-" { return ch }
            return "_"
        }
        return "site-" + String(safe)
    }

    /// 按登录站点标识（如 "youtube.com"）找到对应隔离定义；未知站点返回 nil。
    public static func forLoginSite(_ site: String) -> CookieSite? {
        let identifier = normalizedHost(site)
        return all.first { $0.key == identifier } ?? forHost(identifier)
    }

    /// Accept a web address or a bare domain. Never pass pasted credentials or
    /// a non-web scheme to the embedded browser.
    public static func loginURL(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"), !trimmed.hasPrefix("//"),
              trimmed.rangeOfCharacter(from: .newlines) == nil else { return nil }
        let address = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, let host = url.host, host.contains("."),
              validHost(host), url.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return url
    }

    private static func validHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }

    public static func accountSites(savedKeys: Set<String>) -> [CookieSite] {
        let others: [CookieSite] = savedKeys.sorted().compactMap { key in
            guard key.hasPrefix("site-") else { return nil }
            let host = String(key.dropFirst(5))
            guard validHost(host), dynamicKey(forHost: host) == key, forHost(host) == nil else { return nil }
            return CookieSite(key: key, hosts: [host], allowedCookieDomains: [host], authCookieNames: [])
        }
        return all + others
    }

    public enum AccountStatus: Equatable, Sendable {
        case signedIn, signedOut, expired, uncertain
    }

    public static func accountStatus(
        _ site: CookieSite, records: [NetscapeCookieFile.Record], now: Date = Date()
    ) -> AccountStatus {
        let dynamic = site.authCookieNames.isEmpty
        if !dynamic && savedLoginVerdict(site, records: records, now: now) == .ready { return .signedIn }
        let relevant = records.filter { record in
            dynamic ? domainMatches(host: site.loginSite, cookieDomain: record.domain)
                : domainAllowed(site, record.domain) && site.authCookieNames.contains(record.name)
        }
        if !relevant.isEmpty && relevant.allSatisfy({ ($0.expiresEpochSeconds ?? Int.max) <= Int(now.timeIntervalSince1970) }) {
            return .expired
        }
        return dynamic ? .uncertain : .signedOut
    }

    /// Account UI must not misreport an unreadable saved jar as signed out.
    public static func accountStatus(
        _ site: CookieSite, reading load: () throws -> [NetscapeCookieFile.Record], now: Date = Date()
    ) -> AccountStatus {
        do {
            return accountStatus(site, records: try load(), now: now)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return accountStatus(site, records: [], now: now)
        } catch {
            return .uncertain
        }
    }

    /// A shared parent domain may also serve other accounts. Remove only
    /// parent cookies that this login actually saved, never a sibling's jar.
    public static func belongsToLogin(_ cookie: HTTPCookie, site: CookieSite, saved: [NetscapeCookieFile.Record]) -> Bool {
        if !site.authCookieNames.isEmpty { return domainAllowed(site, cookie.domain) }
        let domain = normalizedHost(cookie.domain)
        if domain == site.loginSite { return true }
        return domainMatches(host: site.loginSite, cookieDomain: domain) && saved.contains {
            normalizedHost($0.domain) == domain && $0.path == cookie.path && $0.name == cookie.name && $0.value == cookie.value
        }
    }

    /// 按下载 URL 的 host 选择对应 cookie jar（无匹配返回 nil → 该下载不带 cookies）。
    public static func forHost(_ host: String) -> CookieSite? {
        let h = host.lowercased()
        for site in all where site.hosts.contains(where: { h == $0 || h.hasSuffix("." + $0) }) {
            return site
        }
        return nil
    }

    /// 从 URL 取 host；兼容用户粘贴的无 scheme 链接（"youtu.be/abc"）。
    public static func host(of url: URL?) -> String? {
        guard let url else { return nil }
        return host(ofURLString: url.absoluteString)
    }

    /// 从 URL 字符串取 host（小写）；无 scheme 时按 https 补全后再解析。
    public static func host(ofURLString value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let host = URL(string: trimmed)?.host, !host.isEmpty {
            return host.lowercased()
        }
        guard !trimmed.contains("://"),
              let host = URL(string: "https://" + trimmed)?.host,
              !host.isEmpty else { return nil }
        return host.lowercased()
    }

    /// 登录站点标识 + 失败 URL → 已注册站点。先看站点标识（"youtube.com" / "youtu.be"），
    /// 再看失败 URL 的 host（短链、嵌入域名都归到同一个站点）。
    public static func knownSite(site: String, failedURL: URL?) -> CookieSite? {
        if let known = forLoginSite(site) { return known }
        if let known = forHost(normalizedHost(site)) { return known }
        if let failedHost = host(of: failedURL), let known = forHost(failedHost) { return known }
        return nil
    }

    /// 规范化的登录站点标识：已注册站点统一成 "youtube.com" / "bilibili.com"，其它站点原样返回。
    /// 登录窗、队列重试与 yt-dlp 选 jar 都以它为准，避免 youtu.be 与 youtube.com 各写各的。
    public static func loginSiteIdentifier(site: String, failedURL: URL?) -> String {
        knownSite(site: site, failedURL: failedURL)?.loginSite ?? site
    }

    /// 登录窗的唯一判定：状态指示与保存都用它，二者永远不会互相矛盾。
    /// - 已注册站点：在未过期、属于该站点的 cookie 里必须有真正的认证 cookie 才算 ready。
    /// - 未注册站点：按站点 host 与失败 URL host 取 cookie，非空即 ready（如 Cloudflare 验证）。
    /// 判定从不要求 cookie 域名与原始失败 URL 的 host 匹配（youtu.be / b23.tv / 无 scheme 链接都可用）。
    public static func exportVerdict(
        site: String,
        failedURL: URL?,
        cookies: [HTTPCookie],
        now: Date = Date()
    ) -> CookieExportEvaluation {
        let live = cookies.filter { cookie in
            guard let expires = cookie.expiresDate else { return true }
            return expires > now
        }
        if let known = knownSite(site: site, failedURL: failedURL) {
            let scoped = filterToSite(live, known)
            let verdict: CookieExportVerdict
            if scoped.isEmpty {
                verdict = .empty
            } else if containsAuthCookie(known, scoped) {
                verdict = .ready
            } else {
                verdict = .signedOut
            }
            return CookieExportEvaluation(verdict: verdict, cookies: scoped, jarKey: known.key, knownSite: known)
        }

        var hosts: [String] = []
        let siteHost = normalizedHost(site)
        if !siteHost.isEmpty { hosts.append(siteHost) }
        if let failedHost = host(of: failedURL), !hosts.contains(failedHost) { hosts.append(failedHost) }
        let scoped = live.filter { cookie in
            hosts.contains { domainMatches(host: $0, cookieDomain: cookie.domain) }
        }
        let jarKey = dynamicKey(forHost: site) ?? hosts.first.flatMap { dynamicKey(forHost: $0) }
        return CookieExportEvaluation(
            verdict: scoped.isEmpty ? .empty : .ready,
            cookies: scoped,
            jarKey: jarKey,
            knownSite: nil
        )
    }

    /// 设置里的站点登录状态：只看已保存的 jar 里有没有未过期的认证 cookie。
    /// 只返回判定，不返回也不记录任何 cookie 内容。
    /// - ready：有未过期的认证 cookie，下载时会带上登录状态。
    /// - signedOut：jar 里只剩访客 cookie 或认证 cookie 都已过期。
    /// - empty：没有属于该站点的可用记录。
    public static func savedLoginVerdict(
        _ site: CookieSite,
        records: [NetscapeCookieFile.Record],
        now: Date = Date()
    ) -> CookieExportVerdict {
        let nowSeconds = Int(now.timeIntervalSince1970)
        let live = records.filter { record in
            guard domainAllowed(site, record.domain) else { return false }
            // 没有过期时间的是会话 cookie，下载器同样会带上。
            guard let expiry = record.expiresEpochSeconds else { return true }
            return expiry > nowSeconds
        }
        if live.isEmpty { return .empty }
        return live.contains(where: { site.authCookieNames.contains($0.name) }) ? .ready : .signedOut
    }

    /// 当前会话的认证 cookie 指纹（仅用于内存内比较「网页会话是否与已保存的 jar 相同」，绝不显示或写日志）。
    public static func authSignature(_ site: CookieSite, cookies: [HTTPCookie]) -> Set<String> {
        var signature = Set<String>()
        for cookie in cookies where site.authCookieNames.contains(cookie.name) && domainAllowed(site, cookie.domain) {
            signature.insert(signatureEntry(domain: cookie.domain, name: cookie.name, value: cookie.value))
        }
        return signature
    }

    /// 已保存 jar 的认证 cookie 指纹，与 `authSignature(_:cookies:)` 可直接比较。
    public static func authSignature(_ site: CookieSite, records: [NetscapeCookieFile.Record]) -> Set<String> {
        var signature = Set<String>()
        for record in records where site.authCookieNames.contains(record.name) && domainAllowed(site, record.domain) {
            signature.insert(signatureEntry(domain: record.domain, name: record.name, value: record.value))
        }
        return signature
    }

    private static func signatureEntry(domain: String, name: String, value: String) -> String {
        [normalizedHost(domain), name, value].joined(separator: "\t")
    }

    /// cookie 的 domain 是否属于该站点允许导出的域（处理前导点与子域）。
    public static func domainAllowed(_ site: CookieSite, _ cookieDomain: String) -> Bool {
        let d = String(cookieDomain.lowercased().drop(while: { $0 == "." }))
        return site.allowedCookieDomains.contains(where: { d == $0 || d.hasSuffix("." + $0) })
    }

    /// cookie 的 domain 是否与 host 相关。用于未注册站点的动态 jar 收集，不用于请求发送。
    public static func domainMatches(host: String, cookieDomain: String) -> Bool {
        let h = normalizedHost(host)
        let d = normalizedHost(cookieDomain)
        guard !h.isEmpty, !d.isEmpty else { return false }
        if h == d || d.hasSuffix("." + h) { return true }
        // 允许父域 cookie（例如 host=cn.example.com, cookieDomain=.example.com）。
        return d.contains(".") && h.hasSuffix("." + d)
    }

    /// 请求发送规则：host-only 只匹配本域，domain cookie 另可匹配后代域，均不可向父域发送。
    public static func requestDomainMatches(host: String, cookieDomain: String, includeSubdomains: Bool) -> Bool {
        let h = normalizedHost(host)
        let d = normalizedHost(cookieDomain)
        guard !h.isEmpty, !d.isEmpty else { return false }
        return h == d || (includeSubdomains && h.hasSuffix("." + d))
    }

    /// 记录里是否存在该站点的认证 cookie（且域名属于该站点）——用于「是否真正登录」判定。
    public static func containsAuthCookie(_ site: CookieSite, _ cookies: [HTTPCookie]) -> Bool {
        cookies.contains { site.authCookieNames.contains($0.name) && domainAllowed(site, $0.domain) }
    }

    /// 只保留属于该站点允许域的 cookie（导出隔离用）。
    public static func filterToSite(_ cookies: [HTTPCookie], _ site: CookieSite) -> [HTTPCookie] {
        cookies.filter { domainAllowed(site, $0.domain) }
    }

    /// 只保留与某个 host 明确相关的 cookie。用于未注册站点的动态导出。
    public static func filterToHost(_ cookies: [HTTPCookie], host: String) -> [HTTPCookie] {
        cookies.filter { domainMatches(host: host, cookieDomain: $0.domain) }
    }

    public static func normalizedHost(_ value: String) -> String {
        let rawValue = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parsedHost = URL(string: rawValue)?.host ?? rawValue
        return String(parsedHost.drop(while: { $0 == "." }))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
}

/// 旧版全局 cookies.txt → 按站点拆分的一次性迁移（基于 Netscape 文本行，便于测试）。
public enum CookieMigration {
    /// 把旧的全局 cookies.txt 按域拆分到各站点 jar（cookieDirectory/<key>.txt），完成后删除旧文件。
    /// 幂等：旧文件不存在则不动；目标站点文件已存在（新登录）则不覆盖。
    public static func migrateGlobalToPerSite(legacyGlobal: URL, cookieDirectory: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacyGlobal.path) else { return }
        guard let content = try? String(contentsOf: legacyGlobal, encoding: .utf8) else { return }
        let lines = content.components(separatedBy: "\n")

        for site in CookieSites.all {
            let dataLines = lines.filter { line in
                guard let record = NetscapeCookieFile.parseRecord(line) else { return false }
                return CookieSites.domainAllowed(site, record.domain)
            }
            guard !dataLines.isEmpty else { continue }
            let target = cookieDirectory.appendingPathComponent(site.key + ".txt")
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: target.path, isDirectory: &isDirectory) {
                guard !isDirectory.boolValue else { return }
                continue  // 不覆盖新登录
            }
            let out = (["# Netscape HTTP Cookie File"] + dataLines).joined(separator: "\n") + "\n"
            do {
                try NetscapeCookieFile.writeSecurely(Data(out.utf8), to: target, replacingExisting: false)
            } catch {
                return  // 迁移不完整时保留源文件，后续可重试。
            }
        }
        try? fm.removeItem(at: legacyGlobal)
    }
}
