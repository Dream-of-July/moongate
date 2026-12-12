import XCTest
@testable import MoongateCore

/// 验证「系统代理跟随」：环境变量显式设置代理时，yt-dlp 应收到对应的 --proxy 参数。
/// （系统代理读取走 CFNetwork，依赖运行机环境，无法在单测里确定性断言；
/// 这里覆盖确定性的环境变量优先路径。）
final class SystemProxyTests: XCTestCase {

    func testHTTPSProxyEnvVarProducesProxyArg() {
        let key = "HTTPS_PROXY"
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, "http://127.0.0.1:7890", 1)
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let args = YtDlpEngine.systemProxyArguments()
        // 环境变量优先：应原样作为 --proxy 传给 yt-dlp。
        XCTAssertEqual(args.first, "--proxy")
        XCTAssertTrue(args.contains("http://127.0.0.1:7890"),
                      "应把环境变量里的代理地址传给 yt-dlp，实际：\(args)")
    }

    func testAllProxyEnvVarSocksProducesProxyArg() {
        // 清掉可能干扰的 https/http，单独验证 all_proxy（Clash 常导出 socks）。
        for k in ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"] { unsetenv(k) }
        let key = "ALL_PROXY"
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, "socks5://127.0.0.1:7891", 1)
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let args = YtDlpEngine.systemProxyArguments()
        XCTAssertEqual(args.first, "--proxy")
        XCTAssertTrue(args.contains("socks5://127.0.0.1:7891"), "实际：\(args)")
    }

    // MARK: ffmpeg (HLS subtitles)

    /// ffmpeg only speaks to plain HTTP proxies: the first such candidate is used, SOCKS and
    /// TLS proxies are skipped.
    func testFfmpegTakesTheFirstPlainHTTPProxy() {
        XCTAssertEqual(
            YtDlpEngine.ffmpegHTTPProxy(from: ["socks5://127.0.0.1:7891", "http://127.0.0.1:7890", "http://10.0.0.1:80"]),
            "http://127.0.0.1:7890"
        )
        XCTAssertEqual(YtDlpEngine.ffmpegHTTPProxy(from: [" HTTP://proxy.local:3128 "]), "HTTP://proxy.local:3128")
        XCTAssertNil(YtDlpEngine.ffmpegHTTPProxy(from: ["socks5://127.0.0.1:7891", "https://secure.proxy:443", "127.0.0.1:7890"]))
        XCTAssertNil(YtDlpEngine.ffmpegHTTPProxy(from: []))
    }

    func testProxyCandidatesKeepYtDlpsFirstChoice() {
        for k in ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"] {
            let previous = ProcessInfo.processInfo.environment[k]
            unsetenv(k)
            addTeardownBlock {
                if let previous { setenv(k, previous, 1) } else { unsetenv(k) }
            }
        }
        setenv("ALL_PROXY", "socks5://127.0.0.1:7891", 1)
        setenv("HTTP_PROXY", "http://127.0.0.1:7890", 1)

        let candidates = YtDlpEngine.systemProxyCandidates()
        XCTAssertEqual(Array(candidates.prefix(2)), ["http://127.0.0.1:7890", "socks5://127.0.0.1:7891"])
        XCTAssertEqual(YtDlpEngine.systemProxyArguments(), ["--proxy", "http://127.0.0.1:7890"])
        XCTAssertEqual(YtDlpEngine.ffmpegHTTPProxy(), "http://127.0.0.1:7890")
    }

    func testHLSSubtitleFetchPassesTheProxyBeforeTheInput() {
        let output = URL(fileURLWithPath: "/tmp/clip.en.srt")
        XCTAssertEqual(
            YtDlpEngine.hlsSubtitleArguments(m3u8: "https://cdn.example/sub.m3u8", output: output, proxy: "http://127.0.0.1:7890"),
            ["-y", "-http_proxy", "http://127.0.0.1:7890", "-i", "https://cdn.example/sub.m3u8", "/tmp/clip.en.srt"]
        )
        XCTAssertEqual(
            YtDlpEngine.hlsSubtitleArguments(m3u8: "https://cdn.example/sub.m3u8", output: output, proxy: nil),
            ["-y", "-i", "https://cdn.example/sub.m3u8", "/tmp/clip.en.srt"],
            "no usable proxy: the command is what it always was"
        )
    }
}
