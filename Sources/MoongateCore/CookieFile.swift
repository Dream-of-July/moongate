import Foundation

// MARK: - Netscape cookies.txt

/// 把 App 内 WKWebView 登录后取到的 cookies 导出成 yt-dlp 可读的 Netscape 格式文件。
/// 文件属于登录凭证，权限固定 0600，只落在本地 Application Support 目录。
public enum NetscapeCookieFile {
    public struct Record: Sendable, Equatable {
        public let domain: String
        public let path: String
        public let isSecure: Bool
        public let expiresEpochSeconds: Int?
        public let name: String
        public let value: String
        public let includeSubdomains: Bool

        public init(
            domain: String, path: String, isSecure: Bool, expiresEpochSeconds: Int?,
            name: String, value: String, includeSubdomains: Bool? = nil
        ) {
            self.domain = domain
            self.path = path
            self.isSecure = isSecure
            self.expiresEpochSeconds = expiresEpochSeconds
            self.name = name
            self.value = value
            self.includeSubdomains = includeSubdomains ?? domain.hasPrefix(".")
        }
    }

    /// 凭证文件创建属性：POSIX 平台 0600；Windows 无 POSIX 权限位（详见 docs/WINDOWS.md）。
    static var secureFileAttributes: [FileAttributeKey: Any]? {
        #if os(Windows)
        return nil
        #else
        return [.posixPermissions: 0o600]
        #endif
    }


    /// 写入 Netscape 格式 cookies 文件（覆盖旧内容）。
    /// - 首行固定 "# Netscape HTTP Cookie File"。
    /// - 每行 7 个制表符分隔字段：domain、includeSubdomains、path、secure、expiry、name、value；
    ///   domain 以 "." 开头时 includeSubdomains 为 TRUE。
    /// - session cookie 的 expiry 写 0。
    /// - 字段里含制表符或换行会破坏行格式，这类 cookie 直接跳过。
    /// - 自动创建父目录，文件权限设为 0600。
    public static func write(cookies: [HTTPCookie], to url: URL) throws {
        var lines = ["# Netscape HTTP Cookie File"]
        for cookie in cookies {
            let textFields = [cookie.domain, cookie.path, cookie.name, cookie.value]
            if textFields.contains(where: { field in
                field.contains("\t") || field.contains("\n") || field.contains("\r")
            }) {
                continue
            }
            let includeSubdomains = cookie.domain.hasPrefix(".") ? "TRUE" : "FALSE"
            let secure = cookie.isSecure ? "TRUE" : "FALSE"
            let expiry: Int
            if cookie.isSessionOnly {
                expiry = 0
            } else if let date = cookie.expiresDate {
                expiry = max(0, Int(date.timeIntervalSince1970))
            } else {
                expiry = 0
            }
            lines.append([
                cookie.domain, includeSubdomains, cookie.path,
                secure, String(expiry), cookie.name, cookie.value,
            ].joined(separator: "\t"))
        }

        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try writeSecurely(data, to: url)
    }

    /// 先在同目录写完 0600 临时文件，再提交；失败只清理本次创建的临时文件。
    static func writeSecurely(_ data: Data, to url: URL, replacingExisting: Bool = true) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
        }
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(
            atPath: temp.path,
            contents: nil,
            attributes: Self.secureFileAttributes
        ) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
        }
        var ownsTemporaryFile = true
        defer {
            if ownsTemporaryFile { try? fm.removeItem(at: temp) }
        }
        let handle = try FileHandle(forWritingTo: temp)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        if replacingExisting && fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temp, options: .usingNewMetadataOnly)
        } else {
            try fm.moveItem(at: temp, to: url)
        }
        ownsTemporaryFile = false
    }

    /// 读取 Netscape 格式 cookies 文件，跳过注释、空行与字段不足的行。
    public static func read(from url: URL) throws -> [Record] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try readExisting(from: url)
    }

    /// Reads an enumerated jar without treating inability to open it as an empty jar.
    public static func readExisting(from url: URL) throws -> [Record] {
        let content = try String(contentsOf: url, encoding: .utf8)
        return content.components(separatedBy: "\n").compactMap(parseRecord)
    }

    static func parseRecord(_ rawLine: String) -> Record? {
        var line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if line.hasPrefix("#HttpOnly_") {
            line.removeFirst("#HttpOnly_".count)
        } else if line.hasPrefix("#") {
            return nil
        }
        let fields = line.components(separatedBy: "\t")
        guard fields.count >= 7, !fields[0].isEmpty else { return nil }
        let expiry = Int(fields[4]).flatMap { $0 > 0 ? $0 : nil }
        return Record(
            domain: fields[0],
            path: fields[2],
            isSecure: fields[3].caseInsensitiveCompare("TRUE") == .orderedSame,
            expiresEpochSeconds: expiry,
            name: fields[5],
            value: fields[6],
            includeSubdomains: fields[1].caseInsensitiveCompare("TRUE") == .orderedSame
        )
    }

    /// 为指定 URL 从 Netscape jar 生成 HTTP Cookie header。
    public static func cookieHeader(for url: URL, from fileURL: URL) -> String? {
        guard let host = url.host else { return nil }
        let isHTTPS = (url.scheme?.lowercased() == "https")
        let requestPath = url.path.isEmpty ? "/" : url.path
        let now = Int(Date().timeIntervalSince1970)
        let pairs = ((try? read(from: fileURL)) ?? []).filter { record in
            if record.isSecure && !isHTTPS { return false }
            if let expiry = record.expiresEpochSeconds, expiry <= now { return false }
            if !CookieSites.requestDomainMatches(
                host: host, cookieDomain: record.domain, includeSubdomains: record.includeSubdomains
            ) { return false }
            let cookiePath = record.path.isEmpty ? "/" : record.path
            return requestPath == cookiePath
                || requestPath.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/")
        }
        .sorted { lhs, rhs in lhs.path.count > rhs.path.count }
        .map { "\($0.name)=\($0.value)" }
        guard !pairs.isEmpty else { return nil }
        return pairs.joined(separator: "; ")
    }

    /// 删除 cookies 文件（清除登录态）；文件不存在时静默忽略。
    public static func clear(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
