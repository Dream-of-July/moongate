import XCTest
@testable import MoongateCore

#if !os(Windows)
/// Phase 3：支持自定义 Homebrew prefix / 非标准安装位置的二进制搜索目录（纯函数）。
/// The directories now come from `ComponentLocator`, shared by the engine and the setup check.
final class BinaryLocationTests: XCTestCase {
    private func dirs(_ env: [String: String], tool: ComponentLocator.Tool = .ytDlp) -> [String] {
        ComponentLocator(environment: env, managedBinDirectory: nil, isExecutable: { _ in false })
            .searchDirectories(for: tool)
    }

    func testIncludesCustomHomebrewPrefixFirstThenStandardThenPath() {
        let dirs = dirs([
            "HOMEBREW_PREFIX": "/Users/x/homebrew",
            "PATH": "/custom/bin:/opt/homebrew/bin",
        ])
        // 自定义前缀的 bin 最先搜。
        XCTAssertEqual(dirs.first, "/Users/x/homebrew/bin")
        // 标准前缀仍在。
        XCTAssertTrue(dirs.contains("/opt/homebrew/bin"))
        XCTAssertTrue(dirs.contains("/usr/local/bin"))
        XCTAssertTrue(dirs.contains("/usr/bin"))
        // PATH 里的目录也纳入搜索。
        XCTAssertTrue(dirs.contains("/custom/bin"))
        // 去重保序：/opt/homebrew/bin 只出现一次。
        XCTAssertEqual(dirs.filter { $0 == "/opt/homebrew/bin" }.count, 1)
    }

    func testDefaultsWhenNoCustomEnvironment() {
        XCTAssertEqual(dirs([:]), ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"])
    }

    func testEmptyHomebrewPrefixIgnored() {
        let dirs = dirs(["HOMEBREW_PREFIX": ""])
        XCTAssertFalse(dirs.contains("/bin"))
        XCTAssertEqual(dirs.first, "/opt/homebrew/bin")
    }
}
#endif
