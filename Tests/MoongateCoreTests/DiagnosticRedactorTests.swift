import XCTest
@testable import MoongateCore

/// Every sample is shaped like real yt-dlp / ffmpeg output. All values are
/// made up for the test; none is a real token, cookie or signed URL.
final class DiagnosticRedactorTests: XCTestCase {
    private let redactor = DiagnosticRedactor(homeDirectory: "/Users/tester")

    func testHeaderLinesKeepOnlyTheHeaderName() {
        let samples: [(String, String)] = [
            ("Cookie: SESSDATA=abc123; bili_jct=def456", "Cookie: [redacted]"),
            ("Set-Cookie: YSC=xyz; Path=/; Secure", "Set-Cookie: [redacted]"),
            ("Authorization: Basic dXNlcjpwYXNz", "Authorization: [redacted]"),
            ("Proxy-Authorization: Basic cHJveHk6c2VjcmV0", "Proxy-Authorization: [redacted]"),
            (
                "[debug] Request headers: {'User-Agent': 'Mozilla/5.0', 'Cookie': 'a=b; c=d'}",
                "[debug] Request headers: {'User-Agent': 'Mozilla/5.0', 'Cookie': [redacted]"
            ),
        ]
        for (input, expected) in samples {
            XCTAssertEqual(redactor.redactLine(input), expected, input)
        }
        let cookieLine = redactor.redact("Cookie: a=b; c=d")
        XCTAssertFalse(cookieLine.contains("c=d"), "the existing first-value-only gap must not exist here")
    }

    func testBearerAndOpenAIStyleKeys() {
        let line = redactor.redactLine(
            "HTTP 401 for Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig with key sk-test_ABCDEFGHIJKLMNOPQRST"
        )
        XCTAssertEqual(line, "HTTP 401 for Bearer [token] with key [token]")
    }

    func testCredentialKeyValuePairsKeepTheKey() {
        let line = redactor.redactLine(
            "[debug] cookie values token=t0ken-value api_key: k3y SESSDATA=0a1b2c bili_jct=99ff sid=s1 x-amz-security-token=zzz"
        )
        XCTAssertEqual(
            line,
            "[debug] cookie values token=[redacted] api_key: [redacted] SESSDATA=[redacted] bili_jct=[redacted] sid=[redacted] x-amz-security-token=[redacted]"
        )
    }

    func testCommandLinePasswordFlags() {
        let line = redactor.redactLine(
            "[debug] Command-line config: ['--username', 'someone', '--password', 'hunter22', '-f', 'best']"
        )
        XCTAssertEqual(
            line,
            "[debug] Command-line config: ['--username', '[redacted]', '--password', '[redacted]', '-f', 'best']"
        )
    }

    func testURLCredentialsQueryAndFragmentAreRemoved() {
        XCTAssertEqual(
            redactor.redactLine("ERROR: Unable to connect to proxy http://alice:pa55@proxy.example.com:8080/ (timed out)"),
            "ERROR: Unable to connect to proxy http://[cred]@proxy.example.com:8080/ (timed out)"
        )
        XCTAssertEqual(
            redactor.redactLine("[download] Destination https://www.example.com/watch/v1?id=42&token=abc#t=10"),
            "[download] Destination https://www.example.com/watch/v1"
        )
    }

    func testSignedMediaHostsLoseTheWholePath() {
        let youtube = redactor.redactLine(
            "ERROR: unable to download video data: HTTP Error 403: Forbidden (https://rr3---sn-a5mekn6s.googlevideo.com/videoplayback?expire=1700000000&sig=AOq0QJ8wRAIg&n=abc)"
        )
        XCTAssertEqual(
            youtube,
            "ERROR: unable to download video data: HTTP Error 403: Forbidden (https://rr3---sn-a5mekn6s.googlevideo.com/[signed])"
        )
        let bilibili = redactor.redactLine(
            "[dashsegments] https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/12/34/5678/5678-1-30080.m4s?deadline=1&upsig=ff00"
        )
        XCTAssertEqual(bilibili, "[dashsegments] https://upos-sz-mirrorcos.bilivideo.com/[signed]")
    }

    func testHomeDirectoryAndAbsolutePathsKeepOnlyTheFileName() {
        // Like sanitizedReason, a path component stops at a space; the user name is gone either way.
        let cookies = redactor.redactLine(
            "[debug] Command-line config: ['--cookies', '/Users/tester/Library/Application Support/x/cookies.txt']"
        )
        XCTAssertEqual(cookies, "[debug] Command-line config: ['--cookies', 'Application Support/x/cookies.txt']")
        XCTAssertEqual(
            redactor.redactLine("ERROR: unable to open for writing: [Errno 13] Permission denied: '/Volumes/Backup/Movies/clip.mp4.part'"),
            "ERROR: unable to open for writing: [Errno 13] Permission denied: 'clip.mp4.part'"
        )
        XCTAssertEqual(
            redactor.redactLine("ffmpeg: /Users/tester/Downloads/a.mp4: No such file"),
            "ffmpeg: a.mp4: No such file"
        )
        XCTAssertEqual(redactor.redactLine(#"C:\Users\tester\Videos\clip.mp4 missing"#), "clip.mp4 missing")
        XCTAssertFalse(redactor.redact("cwd /Users/tester").contains("tester"))
    }

    func testNetscapeCookieLinesAreDropped() {
        let text = """
        # Netscape HTTP Cookie File
        .bilibili.com\tTRUE\t/\tFALSE\t1767225600\tSESSDATA\tfake%2Cvalue
        #HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t1767225600\t__Secure-3PSID\tfakevalue
        [youtube] Extracting URL
        """
        XCTAssertEqual(redactor.redact(text), "# Netscape HTTP Cookie File\n[youtube] Extracting URL")
    }

    func testLongOpaqueFragmentsBecomeTokens() {
        XCTAssertEqual(
            redactor.redactLine("visitor 0123456789abcdef0123456789abcdef seen"),
            "visitor [token] seen"
        )
        XCTAssertEqual(
            redactor.redactLine("an_extraordinarily_long_identifier_without_digits stays"),
            "an_extraordinarily_long_identifier_without_digits stays"
        )
        XCTAssertEqual(
            redactor.redactLine("https://api.example.com/api/v1/items/12345/details/more"),
            "https://api.example.com/api/v1/items/12345/details/more"
        )
    }

    func testKnownSecretsAreMaskedWherePresent() {
        let redactor = DiagnosticRedactor(homeDirectory: "/Users/tester", knownSecrets: ["my-proxy-pw", "", "ab"])
        XCTAssertEqual(redactor.redactLine("login with my-proxy-pw failed ab"), "login with [redacted] failed ab")
    }

    // Values below are made up (documentation IP range, invented ids); the shapes follow
    // urllib3's "Max retries exceeded with url:" message, which prints a relative URL.

    func testRelativeSignedURLInANetworkErrorLosesItsQuery() {
        let googlevideo = "ERROR: unable to download video data: HTTPSConnectionPool(host='rr3---sn-abc.googlevideo.com', port=443): "
            + "Max retries exceeded with url: /videoplayback?expire=1765500000&ei=abc&ip=203.0.113.45&id=o-AB12&itag=137"
            + "&sig=AJfQdSswRQIh&lsig=APaTxxMw&n=Xy12 (Caused by ConnectTimeoutError(<urllib3.connection.HTTPSConnection>, 'Connection timed out'))"
        let redacted = redactor.redactLine(googlevideo) ?? ""
        XCTAssertEqual(
            redacted,
            "ERROR: unable to download video data: HTTPSConnectionPool(host='rr3---sn-abc.googlevideo.com', port=443): "
                + "Max retries exceeded with url: /[signed] (Caused by ConnectTimeoutError(<urllib3.connection.HTTPSConnection>, 'Connection timed out'))"
        )
        for leaked in ["203.0.113.45", "1765500000", "AJfQdSswRQIh", "APaTxxMw", "videoplayback"] {
            XCTAssertFalse(redacted.contains(leaked), leaked)
        }

        let bilivideo = "ERROR: HTTPSConnectionPool(host='upos-sz-mirrorcos.bilivideo.com', port=443): Max retries exceeded with url: "
            + "/upgcxcode/12/34/5678/5678-1-30080.m4s?e=ig8euxZM2rNcNbdlhoNvNC8BqJIzNbfqXBvEqxTEto8BTrNvN0GvT90W5JZMkX_YN0MvXg8gNEV4NC8xNEV4N03eN0B5tZlqNxTEto8BTrNvNeZVuJ10Kj_g2UB02J0mN0B5tZlqNCNEto8BTrNvNC7MTX502C8f2jmMQJ6mqF2fka1mqx6gqj0eN0B599M=&deadline=1765503600&oi=3405803821&trid=0123abcd&mid=12345678&upsig=0f1e2d3c4b5a69788796a5b4c3d2e1f0 (Caused by ProtocolError('Connection aborted.'))"
        let biliRedacted = redactor.redactLine(bilivideo) ?? ""
        for leaked in ["3405803821", "12345678", "1765503600", "0123abcd", "0f1e2d3c4b5a69788796a5b4c3d2e1f0", "30080.m4s"] {
            XCTAssertFalse(biliRedacted.contains(leaked), leaked)
        }
        XCTAssertTrue(biliRedacted.contains("Max retries exceeded with url: /[signed] (Caused by ProtocolError"), biliRedacted)
    }

    func testRelativeURLOnAnOrdinaryHostKeepsItsPathOnly() {
        XCTAssertEqual(
            redactor.redactLine("HTTPSConnectionPool(host='media.example.net', port=443): Max retries exceeded with url: /clips/intro.mp4?ip=203.0.113.9&mid=42 (Caused by X)"),
            "HTTPSConnectionPool(host='media.example.net', port=443): Max retries exceeded with url: /clips/intro.mp4 (Caused by X)"
        )
        // The remainder of an absolute URL is never taken for a relative one.
        XCTAssertEqual(
            redactor.redactLine("GET https://media.example.net/clips/intro.mp4?token=abc failed"),
            "GET https://media.example.net/clips/intro.mp4 failed"
        )
        XCTAssertEqual(redactor.redactLine("Is it /clips/intro.mp4?"), "Is it /clips/intro.mp4?")
    }

    func testQuotedValuesAreMaskedAndTheQuotesKept() {
        XCTAssertEqual(
            redactor.redactLine(#"{'password': 'hunter22', "token": "abc123"}"#),
            #"{'password': '[redacted]', "token": "[redacted]"}"#
        )
        XCTAssertEqual(
            redactor.redactLine(#"{"access_token": "ya29.shortTok", "password": "two words"}"#),
            #"{"access_token": "[redacted]", "password": "[redacted]"}"#
        )
    }

    func testCompoundAndSiteSpecificKeysAreMasked() {
        XCTAssertEqual(redactor.redactLine("client_secret=s3cr3tvalue"), "client_secret=[redacted]")
        XCTAssertEqual(redactor.redactLine("x-api-key: abcd1234efgh"), "x-api-key: [redacted]")
        XCTAssertEqual(
            redactor.redactLine("--extractor-args youtube:po_token=web+MnQx"),
            "--extractor-args youtube:po_token=[redacted]"
        )
        XCTAssertEqual(redactor.redactLine("csrf=1a2b3c access_key=9f8e7d"), "csrf=[redacted] access_key=[redacted]")
        XCTAssertEqual(
            redactor.redactLine("lsig=APaT expire=1765500000 ip=203.0.113.45 mid=12345678 oi=3405803821"),
            "lsig=[redacted] expire=[redacted] ip=[redacted] mid=[redacted] oi=[redacted]"
        )
        // Ordinary words that merely contain those letters stay.
        XCTAssertEqual(redactor.redactLine("skipped 3 items, midway: ok"), "skipped 3 items, midway: ok")
    }

    func testMultiLineStderrTailKeepsOrdinaryLines() {
        let tail = """
        [youtube] Extracting URL: https://www.youtube.com/watch?v=dQw4w9WgXcQ
        WARNING: [youtube] No supported JavaScript runtime could be found.
        ERROR: [youtube] dQw4w9WgXcQ: Requested format is not available. Use --list-formats for a list of available formats
        """
        XCTAssertEqual(
            redactor.redact(tail),
            """
            [youtube] Extracting URL: https://www.youtube.com/watch
            WARNING: [youtube] No supported JavaScript runtime could be found.
            ERROR: [youtube] dQw4w9WgXcQ: Requested format is not available. Use --list-formats for a list of available formats
            """
        )
        XCTAssertEqual(redactor.redact(""), "")
    }
}
