namespace Moongate.Core;

/// <summary>一条待导出的 cookie（来自 GUI 层 WebView2 登录会话）。</summary>
public sealed record CookieRecord
{
    public required string Domain { get; init; }
    public required string Path { get; init; }
    public required string Name { get; init; }
    public required string Value { get; init; }
    public bool IsSecure { get; init; }
    /// <summary>显式的 Netscape 子域标记；null 保留旧调用按 Domain 前导点推断的行为。</summary>
    public bool? IncludeSubdomains { get; init; }
    public bool IsHttpOnly { get; init; }
    /// <summary>过期时间（Unix 秒）；null 表示 session cookie（落盘写 0）。</summary>
    public long? ExpiresEpochSeconds { get; init; }
}

/// <summary>
/// 把 App 内 WebView 登录后取到的 cookies 导出成 yt-dlp 可读的 Netscape 格式文件。
/// 文件属于登录凭证，只落在本地应用数据目录。
/// </summary>
public static class NetscapeCookieFile
{
    /// <summary>
    /// 写入 Netscape 格式 cookies 文件（覆盖旧内容）。
    /// - 首行固定 "# Netscape HTTP Cookie File"。
    /// - 每行 7 个制表符分隔字段：domain、includeSubdomains、path、secure、expiry、name、value；
    ///   domain 以 "." 开头时 includeSubdomains 为 TRUE。
    /// - session cookie 的 expiry 写 0。
    /// - 字段里含制表符或换行会破坏行格式，这类 cookie 直接跳过。
    /// - 自动创建父目录。
    /// </summary>
    public static void Write(IEnumerable<CookieRecord> cookies, string path)
    {
        var lines = new List<string> { "# Netscape HTTP Cookie File" };
        foreach (var cookie in cookies)
        {
            var textFields = new[] { cookie.Domain, cookie.Path, cookie.Name, cookie.Value };
            if (textFields.Any(f => f.Contains('\t') || f.Contains('\n') || f.Contains('\r')))
            {
                continue;
            }
            var includeSubdomains = (cookie.IncludeSubdomains ?? cookie.Domain.StartsWith('.')) ? "TRUE" : "FALSE";
            var domain = cookie.IsHttpOnly ? "#HttpOnly_" + cookie.Domain : cookie.Domain;
            var secure = cookie.IsSecure ? "TRUE" : "FALSE";
            var expiry = cookie.ExpiresEpochSeconds is { } epoch ? Math.Max(0, epoch) : 0;
            lines.Add(string.Join('\t',
                domain, includeSubdomains, cookie.Path,
                secure, expiry.ToString(), cookie.Name, cookie.Value));
        }

        var fullPath = Path.GetFullPath(path);
        var parent = Path.GetDirectoryName(fullPath)!;
        Directory.CreateDirectory(parent);
        var temporary = Path.Combine(parent, $".{Path.GetFileName(fullPath)}.{Guid.NewGuid():N}.tmp");
        var options = new FileStreamOptions
        {
            Mode = FileMode.CreateNew,
            Access = FileAccess.Write,
            Share = FileShare.None,
        };
        if (!OperatingSystem.IsWindows())
            options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        var ownsTemporaryFile = false;
        try
        {
            using (var stream = new FileStream(temporary, options))
            {
                ownsTemporaryFile = true;
                stream.Write(System.Text.Encoding.UTF8.GetBytes(string.Join('\n', lines) + "\n"));
                stream.Flush(flushToDisk: true);
            }
            try
            {
                File.Move(temporary, fullPath, overwrite: true);
                ownsTemporaryFile = false;
            }
            catch (Exception error) when (OperatingSystem.IsWindows()
                && error is IOException or UnauthorizedAccessException
                && File.Exists(fullPath))
            {
                // Windows 不允许替换一个仍被别的程序打开着的文件（比如 yt-dlp 正在读旧的 cookies）。
                // 先短暂重试，仍然不行就原地改写：失去原子性，但新的登录态能写进去。
                if (!TryMoveWithRetries(temporary, fullPath))
                {
                    OverwriteInPlace(temporary, fullPath);
                }
                else
                {
                    ownsTemporaryFile = false;
                }
            }
        }
        finally
        {
            if (ownsTemporaryFile)
            {
                try { File.Delete(temporary); } catch { /* 保留最初的写入错误。 */ }
            }
        }
    }

    private static bool TryMoveWithRetries(string temporary, string target)
    {
        for (var attempt = 0; attempt < 3; attempt++)
        {
            Thread.Sleep(50);
            try
            {
                File.Move(temporary, target, overwrite: true);
                return true;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
            }
        }
        return false;
    }

    private static void OverwriteInPlace(string temporary, string target)
    {
        var bytes = File.ReadAllBytes(temporary);
        using var stream = new FileStream(target, FileMode.Open, FileAccess.Write,
            FileShare.ReadWrite | FileShare.Delete);
        stream.SetLength(0);
        stream.Write(bytes);
        stream.Flush(flushToDisk: true);
    }

    /// <summary>删除 cookies 文件（清除登录态）；文件不存在时静默忽略。</summary>
    public static void Clear(string path)
    {
        try { File.Delete(path); } catch { /* 忽略 */ }
    }

    /// <summary>
    /// 读取 Netscape 格式 cookies 文件为记录列表（跳过注释与空行、字段不足的行）。
    /// 用于旧文件迁移与按域过滤。文件不存在返回空列表。
    /// </summary>
    public static List<CookieRecord> Read(string path)
    {
        var records = new List<CookieRecord>();
        if (!File.Exists(path)) return records;
        foreach (var raw in File.ReadAllLines(path))
        {
            var line = raw.TrimEnd('\r');
            var isHttpOnly = line.StartsWith("#HttpOnly_", StringComparison.Ordinal);
            if (isHttpOnly) line = line["#HttpOnly_".Length..];
            else if (line.StartsWith('#')) continue;
            var f = line.Split('\t');
            if (f.Length < 7 || f[0].Length == 0) continue;
            var expiry = long.TryParse(f[4], out var e) && e > 0 ? e : (long?)null;
            records.Add(new CookieRecord
            {
                Domain = f[0],
                IncludeSubdomains = string.Equals(f[1], "TRUE", StringComparison.OrdinalIgnoreCase),
                IsHttpOnly = isHttpOnly,
                Path = f[2],
                IsSecure = string.Equals(f[3], "TRUE", StringComparison.OrdinalIgnoreCase),
                ExpiresEpochSeconds = expiry,
                Name = f[5],
                Value = f[6],
            });
        }
        return records;
    }

    /// <summary>只保留属于该站点允许域的 cookie（导出隔离用）。</summary>
    public static List<CookieRecord> FilterToSite(IEnumerable<CookieRecord> cookies, CookieSite site) =>
        cookies.Where(c => CookieSites.DomainAllowed(site, c.Domain)).ToList();

    /// <summary>为指定 URL 从 Netscape jar 生成 HTTP Cookie header。</summary>
    public static string? CookieHeaderFor(Uri url, string filePath)
    {
        var host = url.Host;
        if (string.IsNullOrEmpty(host)) return null;
        var isHttps = string.Equals(url.Scheme, "https", StringComparison.OrdinalIgnoreCase);
        var requestPath = string.IsNullOrEmpty(url.AbsolutePath) ? "/" : url.AbsolutePath;
        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        var pairs = Read(filePath)
            .Where(record =>
            {
                if (record.IsSecure && !isHttps) return false;
                if (record.ExpiresEpochSeconds is { } expiry && expiry <= now) return false;
                if (!CookieSites.RequestDomainMatches(
                    host, record.Domain, record.IncludeSubdomains ?? record.Domain.StartsWith('.'))) return false;
                var cookiePath = string.IsNullOrEmpty(record.Path) ? "/" : record.Path;
                return requestPath == cookiePath
                    || requestPath.StartsWith(
                        cookiePath.EndsWith('/') ? cookiePath : cookiePath + "/",
                        StringComparison.Ordinal);
            })
            .OrderByDescending(record => record.Path.Length)
            .Select(record => $"{record.Name}={record.Value}")
            .ToList();
        return pairs.Count == 0 ? null : string.Join("; ", pairs);
    }
}
