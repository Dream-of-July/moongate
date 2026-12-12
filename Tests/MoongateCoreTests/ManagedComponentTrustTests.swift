import XCTest
@testable import MoongateCore

final class ManagedComponentTrustTests: XCTestCase {
    private let ytDlpURL = "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos"
    private let ytDlpSums = "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/SHA2-256SUMS"
    private let denoARM = "https://github.com/denoland/deno/releases/download/v2.9.9/deno-aarch64-apple-darwin.zip"
    private let denoARMSum = "https://github.com/denoland/deno/releases/download/v2.9.9/deno-aarch64-apple-darwin.zip.sha256sum"
    private let denoIntel = "https://github.com/denoland/deno/releases/download/v2.9.9/deno-x86_64-apple-darwin.zip"

    private func accepts(_ spec: ManagedComponentSpec, _ string: String) -> Bool {
        guard let url = URL(string: string) else { return false }
        return spec.assetRule.accepts(url)
    }

    // MARK: Allowlist

    func testAcceptsTheRealReleaseURLs() {
        XCTAssertTrue(accepts(.ytDlp, ytDlpURL))
        XCTAssertTrue(accepts(.ytDlp, ytDlpSums))
        XCTAssertTrue(accepts(.deno(cpu: .arm64), denoARM))
        XCTAssertTrue(accepts(.deno(cpu: .arm64), denoARMSum))
        XCTAssertTrue(accepts(.deno(cpu: .x86_64), denoIntel))
        XCTAssertEqual(
            ManagedComponentSpec.ytDlp.assetRule.match(URL(string: ytDlpURL)!),
            .init(tag: "2026.12.06", assetName: "yt-dlp_macos")
        )
    }

    func testRejectsLookalikes() {
        let rejected = [
            "http://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos",          // http
            "https://github.com.evil.example/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos", // other host
            "https://evilgithub.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos",
            "https://api.github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos",
            "https://GITHUB.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos",          // not exact
            "https://github.com:443/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos",      // port
            "https://user@github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos",     // userinfo
            "https://github.com/yt-dlp-fork/yt-dlp/releases/download/2026.12.06/yt-dlp_macos",     // other owner
            "https://github.com/yt-dlp/yt-dlp-nightly-builds/releases/download/2026.12.06/yt-dlp_macos", // other repo
            "https://github.com/YT-DLP/yt-dlp/releases/download/2026.12.06/yt-dlp_macos",          // case
            "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/extra/yt-dlp_macos",    // extra path
            "https://github.com/yt-dlp/yt-dlp/releases/download/yt-dlp_macos",                     // missing tag
            "https://github.com/yt-dlp/yt-dlp/releases/tag/2026.12.06/yt-dlp_macos",               // not download
            "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos?x=1",      // query
            "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos?",         // empty query
            "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos#frag",     // fragment
            "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp",                // wrong asset
            "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_linux",
            "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos.zip",
            "https://github.com/yt-dlp/yt-dlp/releases/download/%2e%2e/yt-dlp_macos",              // encoded traversal
            "https://github.com/yt-dlp/yt-dlp/releases/download/../yt-dlp_macos",
        ]
        for url in rejected {
            XCTAssertFalse(accepts(.ytDlp, url), url)
        }
        // deno: wrong arch asset for this spec, other repo's asset name.
        XCTAssertFalse(accepts(.deno(cpu: .arm64), denoIntel))
        XCTAssertFalse(accepts(.deno(cpu: .arm64), "https://github.com/denoland/deno/releases/download/v2.9.9/yt-dlp_macos"))
        XCTAssertFalse(accepts(.ytDlp, denoARM))
    }

    func testRedirectRuleAcceptsOnlyGitHubAssetHosts() {
        XCTAssertTrue(GitHubReleaseRedirectRule.accepts(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/1?X-Amz=1")!))
        XCTAssertTrue(GitHubReleaseRedirectRule.accepts(URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1?sp=r")!))
        XCTAssertFalse(GitHubReleaseRedirectRule.accepts(URL(string: "http://objects.githubusercontent.com/x")!))
        XCTAssertFalse(GitHubReleaseRedirectRule.accepts(URL(string: "https://evil.example/x")!))
        XCTAssertFalse(GitHubReleaseRedirectRule.accepts(URL(string: "https://objects.githubusercontent.com.evil.example/x")!))
        XCTAssertFalse(GitHubReleaseRedirectRule.accepts(URL(string: "https://raw.githubusercontent.com/x")!))
    }

    func testDenoAssetFollowsArchitecture() {
        XCTAssertEqual(ManagedComponentSpec.deno(cpu: .arm64).assetName, "deno-aarch64-apple-darwin.zip")
        XCTAssertEqual(ManagedComponentSpec.deno(cpu: .x86_64).assetName, "deno-x86_64-apple-darwin.zip")
        XCTAssertEqual(ManagedComponentSpec.deno(cpu: .x86_64).checksumAssetName, "deno-x86_64-apple-darwin.zip.sha256sum")
    }

    func testASRRuntimeManifestRuleIsUnchanged() throws {
        // The generalised rule keeps the case-insensitive project allowlist for the ASR runtime.
        let rule = GitHubReleaseAssetURLRule(owner: "Dream-of-July", repository: "moongate", isCaseSensitive: false)
        XCTAssertTrue(rule.accepts(URL(string: "https://github.com/dream-of-july/Moongate/releases/download/v1/whisper.zip")!))
        XCTAssertFalse(rule.accepts(URL(string: "https://github.com/Dream-of-July/moongate/releases/download/v1/a/b")!))
    }

    // MARK: Checksum files

    func testParsesSHA2_256SUMS() throws {
        let text = """
        1111111111111111111111111111111111111111111111111111111111111111  yt-dlp
        4cc85940e10e5d7f8705d1461dba87fda6d9f703fc3ea3de978349c4492c1417  yt-dlp_macos
        2222222222222222222222222222222222222222222222222222222222222222  yt-dlp_macos.zip
        """
        XCTAssertEqual(
            try ChecksumFile.sha256(for: "yt-dlp_macos", in: text),
            "4cc85940e10e5d7f8705d1461dba87fda6d9f703fc3ea3de978349c4492c1417"
        )
    }

    func testParsesDenoSha256sum() throws {
        let text = "09A92F9C78AE8F6215631156DD5585F038AA81F9E20D185D6F8A7DCFE925E17F  deno-aarch64-apple-darwin.zip\n"
        XCTAssertEqual(
            try ChecksumFile.sha256(for: "deno-aarch64-apple-darwin.zip", in: text),
            "09a92f9c78ae8f6215631156dd5585f038aa81f9e20d185d6f8a7dcfe925e17f"
        )
        XCTAssertEqual(
            try ChecksumFile.sha256(for: "deno-aarch64-apple-darwin.zip", in: "09a92f9c78ae8f6215631156dd5585f038aa81f9e20d185d6f8a7dcfe925e17f *deno-aarch64-apple-darwin.zip"),
            "09a92f9c78ae8f6215631156dd5585f038aa81f9e20d185d6f8a7dcfe925e17f"
        )
    }

    func testChecksumForMissingAssetOrGarbageFails() {
        XCTAssertThrowsError(try ChecksumFile.sha256(for: "yt-dlp_macos", in: "1111111111111111111111111111111111111111111111111111111111111111  yt-dlp\n")) {
            XCTAssertEqual($0 as? ChecksumFileError, .notFound(assetName: "yt-dlp_macos"))
        }
        XCTAssertThrowsError(try ChecksumFile.sha256(for: "yt-dlp_macos", in: "")) {
            XCTAssertEqual($0 as? ChecksumFileError, .malformed)
        }
        XCTAssertThrowsError(try ChecksumFile.sha256(for: "yt-dlp_macos", in: "abc  yt-dlp_macos"))
    }

    // MARK: Versions

    func testVersionParsing() {
        XCTAssertEqual(ManagedComponentSpec.ytDlp.parseVersionOutput("2026.12.06\n"), "2026.12.06")
        XCTAssertNil(ManagedComponentSpec.ytDlp.parseVersionOutput("yt-dlp 2026.12.06"))
        let deno = ManagedComponentSpec.deno(cpu: .arm64)
        XCTAssertEqual(
            deno.parseVersionOutput("deno 2.9.9 (stable, release, aarch64-apple-darwin)\nv8 14.0\ntypescript 5.9\n"),
            "2.9.9"
        )
        XCTAssertNil(deno.parseVersionOutput("node 2.9.9"))
        XCTAssertEqual(deno.version(fromTag: "v2.9.9"), "2.9.9")
        XCTAssertNil(deno.version(fromTag: "2.9.9"))
        XCTAssertEqual(ManagedComponentSpec.ytDlp.version(fromTag: "2026.12.06"), "2026.12.06")
        XCTAssertNil(ManagedComponentSpec.ytDlp.version(fromTag: "v2026.12.06"))
    }

    func testDateTagOrderingIsNumeric() {
        func cmp(_ a: String, _ b: String) -> ComparisonResult? { ComponentVersion.compare(a, b, scheme: .dateTag) }
        XCTAssertEqual(cmp("2026.09.30", "2026.12.06"), .orderedAscending)
        XCTAssertEqual(cmp("2026.12.06", "2026.12.06.1"), .orderedAscending)
        XCTAssertEqual(cmp("2026.12.06.2", "2026.12.06.10"), .orderedAscending)
        XCTAssertEqual(cmp("2027.01.01", "2026.12.31"), .orderedDescending)
        XCTAssertEqual(cmp("2026.12.06", "2026.12.06"), .orderedSame)
        XCTAssertNil(cmp("latest", "2026.12.06"))
    }

    func testSemverOrdering() {
        func cmp(_ a: String, _ b: String) -> ComparisonResult? { ComponentVersion.compare(a, b, scheme: .semver) }
        XCTAssertEqual(cmp("2.9.9", "2.10.0"), .orderedAscending)
        XCTAssertEqual(cmp("2.10.0", "2.9.10"), .orderedDescending)
        XCTAssertEqual(cmp("v2.9.9", "2.9.9"), .orderedSame)
        XCTAssertEqual(cmp("3.0.0-rc.1", "3.0.0"), .orderedAscending)
        XCTAssertEqual(cmp("3.0.0-rc.2", "3.0.0-rc.10"), .orderedAscending)
        XCTAssertNil(cmp("2.9", "2.9.9"))
    }

    // MARK: Policy

    func testCheckIsGatedTo24Hours() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(ComponentUpdatePolicy.isCheckDue(lastCheckedAt: nil, now: base))
        XCTAssertFalse(ComponentUpdatePolicy.isCheckDue(lastCheckedAt: base, now: base.addingTimeInterval(23 * 3600)))
        XCTAssertTrue(ComponentUpdatePolicy.isCheckDue(lastCheckedAt: base, now: base.addingTimeInterval(24 * 3600)))
        XCTAssertTrue(ComponentUpdatePolicy.isCheckDue(lastCheckedAt: base, now: base.addingTimeInterval(-60)), "clock moved back")
    }

    func testDecisionBypassesGateOnlyWhenUrgent() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let soon = base.addingTimeInterval(3600)
        XCTAssertEqual(ComponentUpdatePolicy.decision(isManaged: true, lastCheckedAt: base, now: soon, urgent: false), .skip)
        XCTAssertEqual(ComponentUpdatePolicy.decision(isManaged: true, lastCheckedAt: base, now: soon, urgent: true), .check)
        XCTAssertEqual(ComponentUpdatePolicy.decision(isManaged: false, lastCheckedAt: nil, now: soon, urgent: false), .skip)
        XCTAssertEqual(ComponentUpdatePolicy.decision(isManaged: true, lastCheckedAt: nil, now: soon, urgent: false), .check)
    }

    func testNeedsUpdateNeverDowngrades() {
        XCTAssertTrue(ComponentUpdatePolicy.needsUpdate(installedVersion: nil, latestVersion: "2026.12.06", scheme: .dateTag))
        XCTAssertTrue(ComponentUpdatePolicy.needsUpdate(installedVersion: "2026.11.30", latestVersion: "2026.12.06", scheme: .dateTag))
        XCTAssertFalse(ComponentUpdatePolicy.needsUpdate(installedVersion: "2026.12.06", latestVersion: "2026.12.06", scheme: .dateTag))
        XCTAssertFalse(ComponentUpdatePolicy.needsUpdate(installedVersion: "2026.12.06.1", latestVersion: "2026.12.06", scheme: .dateTag))
        XCTAssertTrue(ComponentUpdatePolicy.needsUpdate(installedVersion: "2.9.9", latestVersion: "2.10.0", scheme: .semver))
        XCTAssertFalse(ComponentUpdatePolicy.needsUpdate(installedVersion: "3.0.0", latestVersion: "2.10.0", scheme: .semver))
    }

    func testOutdatedFailureForcesUpdate() {
        let outdated = """
        WARNING: [youtube] abc: n challenge solving failed: Some formats may be missing.
        ERROR: [youtube] abc: Requested format is not available. Use --list-formats for a list of available formats
        """
        XCTAssertEqual(YtDlpEngine.componentFailureKind(stderr: outdated), .outdatedDownloader)
        XCTAssertEqual(ComponentUpdatePolicy.componentsToUpdateNow(afterFailureStderr: outdated), [.ytDlp, .deno])

        let missing = """
        WARNING: [youtube] No supported JavaScript runtime could be found. Only deno is enabled by default.
        ERROR: [youtube] abc: Requested format is not available. Use --list-formats for a list of available formats
        """
        XCTAssertEqual(YtDlpEngine.componentFailureKind(stderr: missing), .missingScriptRuntime)
        XCTAssertEqual(ComponentUpdatePolicy.componentsToUpdateNow(afterFailureStderr: missing), [.deno])

        XCTAssertEqual(ComponentUpdatePolicy.componentsToUpdateNow(afterFailureStderr: "ERROR: Unable to download webpage: HTTP Error 404"), [])
        XCTAssertNil(YtDlpEngine.componentFailureKind(stderr: "ERROR: [youtube] abc: This video is DRM protected\nWARNING: n challenge solving failed\nERROR: Requested format is not available"))
    }
}
