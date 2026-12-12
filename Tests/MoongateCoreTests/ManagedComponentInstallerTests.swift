import CryptoKit
import XCTest
@testable import MoongateCore

#if os(macOS)
// MARK: - Fakes

/// In-memory GitHub: serves release JSON, checksum files and assets; simulates redirects by
/// offering them to the caller's redirect policy, like URLSession's delegate does.
final class FakeComponentTransport: ComponentDownloadTransport, @unchecked Sendable {
    struct Route {
        var body: Data
        var status: Int = 200
        var redirectTo: URL? = nil
    }

    private let lock = NSLock()
    private var routes: [URL: Route] = [:]
    private(set) var requested: [URL] = []

    func set(_ url: URL, _ route: Route) { lock.withLock { routes[url] = route } }
    func set(_ string: String, body: Data, redirectTo: String? = nil, status: Int = 200) {
        set(URL(string: string)!, Route(body: body, status: status, redirectTo: redirectTo.flatMap(URL.init(string:))))
    }

    var requestedURLs: [URL] { lock.withLock { requested } }

    private func respond(_ url: URL, allowRedirect: (URL) -> Bool) throws -> (Data, ComponentHTTPResponse) {
        let route: Route? = lock.withLock {
            requested.append(url)
            return routes[url]
        }
        guard let route else { return (Data(), ComponentHTTPResponse(statusCode: 404, finalURL: url)) }
        if let target = route.redirectTo {
            guard allowRedirect(target) else {
                return (Data(), ComponentHTTPResponse(statusCode: 302, finalURL: url))
            }
            return (route.body, ComponentHTTPResponse(statusCode: route.status, finalURL: target))
        }
        return (route.body, ComponentHTTPResponse(statusCode: route.status, finalURL: url))
    }

    func data(from url: URL, allowRedirect: @escaping @Sendable (URL) -> Bool) async throws -> (Data, ComponentHTTPResponse) {
        try respond(url, allowRedirect: allowRedirect)
    }

    func download(
        from url: URL,
        to destination: URL,
        maxBytes: Int64,
        allowRedirect: @escaping @Sendable (URL) -> Bool,
        progress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> ComponentHTTPResponse {
        let (data, response) = try respond(url, allowRedirect: allowRedirect)
        if Int64(data.count) > maxBytes { throw ComponentTransportError.tooLarge(limit: maxBytes) }
        try data.write(to: destination)
        progress(Int64(data.count), Int64(data.count))
        return response
    }
}

/// Scripted subprocesses: `zipinfo`, `ditto` and `--version` trial runs.
final class FakeComponentRunner: ComponentProcessRunner, @unchecked Sendable {
    typealias Handler = (URL, [String]) throws -> ComponentProcessResult
    private let lock = NSLock()
    private var calls: [(URL, [String])] = []
    var handler: Handler

    init(handler: @escaping Handler) { self.handler = handler }

    var invocations: [(URL, [String])] { lock.withLock { calls } }

    func run(_ executable: URL, arguments: [String], timeout: TimeInterval) async throws -> ComponentProcessResult {
        lock.withLock { calls.append((executable, arguments)) }
        return try handler(executable, arguments)
    }
}

// MARK: - Tests

final class ManagedComponentInstallerTests: XCTestCase {
    private var root: URL!
    private var store: ManagedComponentStore!
    private var transport: FakeComponentTransport!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    private let ytTag = "2026.12.06"
    private let ytAsset = "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos"
    private let ytSums = "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/SHA2-256SUMS"
    private let denoAsset = "https://github.com/denoland/deno/releases/download/v2.9.9/deno-aarch64-apple-darwin.zip"
    private let denoSum = "https://github.com/denoland/deno/releases/download/v2.9.9/deno-aarch64-apple-darwin.zip.sha256sum"
    private let assetHost = "https://release-assets.githubusercontent.com/github-production-release-asset/1?sp=r&sig=abc"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("managed-components-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = ManagedComponentStore(rootDirectory: root.appendingPathComponent("components", isDirectory: true))
        transport = FakeComponentTransport()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func releaseJSON(tag: String, assets: [(String, String, Int)]) -> Data {
        let list = assets.map { name, url, size in
            #"{"name":"\#(name)","browser_download_url":"\#(url)","size":\#(size)}"#
        }.joined(separator: ",")
        return Data(#"{"tag_name":"\#(tag)","assets":[\#(list)]}"#.utf8)
    }

    /// Serves a yt-dlp release whose asset is `payload`; the checksum matches unless overridden.
    @discardableResult
    private func serveYtDlp(
        tag: String = "2026.12.06",
        payload: Data = Data("fake yt-dlp 2026.12.06".utf8),
        checksum: String? = nil,
        redirectTo: String? = nil
    ) -> Data {
        let asset = "https://github.com/yt-dlp/yt-dlp/releases/download/\(tag)/yt-dlp_macos"
        let sums = "https://github.com/yt-dlp/yt-dlp/releases/download/\(tag)/SHA2-256SUMS"
        transport.set(ManagedComponentSpec.ytDlp.latestReleaseAPIURL.absoluteString, body: releaseJSON(tag: tag, assets: [
            ("yt-dlp", "https://github.com/yt-dlp/yt-dlp/releases/download/\(tag)/yt-dlp", 10),
            ("yt-dlp_macos", asset, payload.count),
            ("SHA2-256SUMS", sums, 200),
        ]))
        let digest = checksum ?? Self.sha256(payload)
        transport.set(sums, body: Data("""
        \(String(repeating: "1", count: 64))  yt-dlp
        \(digest)  yt-dlp_macos
        """.utf8), redirectTo: assetHost)
        transport.set(asset, body: payload, redirectTo: redirectTo ?? assetHost)
        return payload
    }

    private func serveDeno(zip: Data = Data("PK fake deno zip".utf8)) {
        let spec = ManagedComponentSpec.deno(cpu: .arm64)
        transport.set(spec.latestReleaseAPIURL.absoluteString, body: releaseJSON(tag: "v2.9.9", assets: [
            ("deno-aarch64-apple-darwin.zip", denoAsset, zip.count),
            ("deno-aarch64-apple-darwin.zip.sha256sum", denoSum, 96),
            ("deno-x86_64-apple-darwin.zip", "https://github.com/denoland/deno/releases/download/v2.9.9/deno-x86_64-apple-darwin.zip", 1),
        ]))
        transport.set(denoSum, body: Data("\(Self.sha256(zip))  deno-aarch64-apple-darwin.zip\n".utf8), redirectTo: assetHost)
        transport.set(denoAsset, body: zip, redirectTo: assetHost)
    }

    /// Runner that answers `--version` with `versionOutput` and fakes ditto by writing `files`.
    private func runner(
        versionOutput: String = "2026.12.06\n",
        versionExit: Int32 = 0,
        timedOut: Bool = false,
        zipListing: String = "deno\n",
        unpack: @escaping (URL) throws -> Void = { dir in
            try Data("#!deno".utf8).write(to: dir.appendingPathComponent("deno"))
        },
        dittoExit: Int32 = 0
    ) -> FakeComponentRunner {
        FakeComponentRunner { executable, arguments in
            switch executable.path {
            case "/usr/bin/zipinfo":
                return ComponentProcessResult(exitCode: 0, standardOutput: zipListing)
            case "/usr/bin/ditto":
                XCTAssertEqual(Array(arguments.prefix(2)), ["-x", "-k"])
                if dittoExit == 0 { try unpack(URL(fileURLWithPath: arguments[3])) }
                return ComponentProcessResult(exitCode: dittoExit, standardOutput: "")
            default:
                XCTAssertEqual(arguments, ["--version"])
                return ComponentProcessResult(exitCode: versionExit, standardOutput: versionOutput, timedOut: timedOut)
            }
        }
    }

    private func installer(_ runner: FakeComponentRunner) -> ManagedComponentInstaller {
        ManagedComponentInstaller(
            store: store,
            transport: transport,
            runner: runner,
            now: { [fixedDate] in fixedDate },
            removeQuarantine: { _ in }
        )
    }

    private func installedData(_ name: String) -> Data? {
        try? Data(contentsOf: store.binDirectory.appendingPathComponent(name))
    }

    private func stagingIsEmpty() -> Bool {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: store.stagingRootDirectory.path)) ?? []
        return items.isEmpty
    }

    /// Installs an "old" yt-dlp so failure tests can prove bin/ stays untouched.
    private func installOldYtDlp() async throws -> Data {
        let old = serveYtDlp(tag: "2026.11.30", payload: Data("old yt-dlp".utf8))
        let release = try await installer(runner(versionOutput: "2026.11.30\n")).resolveLatestRelease(.ytDlp)
        try await installer(runner(versionOutput: "2026.11.30\n")).install(.ytDlp, release: release)
        return old
    }

    private func assertInstallFails(
        runner: FakeComponentRunner,
        spec: ManagedComponentSpec = .ytDlp,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ check: (Error) -> Void
    ) async throws {
        let before = installedData(spec.executableName)
        let manifestBefore = store.loadManifest()
        do {
            let release = try await installer(runner).resolveLatestRelease(spec)
            try await installer(runner).install(spec, release: release)
            XCTFail("install should fail", file: file, line: line)
        } catch {
            check(error)
        }
        XCTAssertEqual(installedData(spec.executableName), before, "bin/ must stay untouched", file: file, line: line)
        XCTAssertEqual(store.loadManifest().current, manifestBefore.current, file: file, line: line)
        XCTAssertTrue(stagingIsEmpty(), "staging must be deleted", file: file, line: line)
    }

    // MARK: Release metadata

    func testResolvesLatestReleaseFromGitHubJSON() async throws {
        serveYtDlp()
        let release = try await installer(runner()).resolveLatestRelease(.ytDlp)
        XCTAssertEqual(release.tag, "2026.12.06")
        XCTAssertEqual(release.version, "2026.12.06")
        XCTAssertEqual(release.assetURL.absoluteString, ytAsset)
        XCTAssertEqual(release.checksumURL.absoluteString, ytSums)
        XCTAssertEqual(transport.requestedURLs.first?.absoluteString, "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")
    }

    func testReleaseJSONWithForeignAssetURLIsRejected() {
        let json = releaseJSON(tag: ytTag, assets: [
            ("yt-dlp_macos", "https://evil.example/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos", 10),
            ("SHA2-256SUMS", ytSums, 10),
        ])
        XCTAssertThrowsError(try ManagedComponentInstaller.release(fromLatestReleaseJSON: json, spec: .ytDlp)) {
            guard case ManagedComponentError.untrustedURL = $0 else { return XCTFail("\($0)") }
        }
        let otherTag = releaseJSON(tag: ytTag, assets: [
            ("yt-dlp_macos", "https://github.com/yt-dlp/yt-dlp/releases/download/2026.01.01/yt-dlp_macos", 10),
            ("SHA2-256SUMS", ytSums, 10),
        ])
        XCTAssertThrowsError(try ManagedComponentInstaller.release(fromLatestReleaseJSON: otherTag, spec: .ytDlp))
        let noChecksum = releaseJSON(tag: ytTag, assets: [("yt-dlp_macos", ytAsset, 10)])
        XCTAssertThrowsError(try ManagedComponentInstaller.release(fromLatestReleaseJSON: noChecksum, spec: .ytDlp)) {
            XCTAssertEqual($0 as? ManagedComponentError, .missingReleaseAsset("SHA2-256SUMS"))
        }
        let badTag = releaseJSON(tag: "nightly", assets: [])
        XCTAssertThrowsError(try ManagedComponentInstaller.release(fromLatestReleaseJSON: badTag, spec: .ytDlp))
    }

    // MARK: Success

    func testInstallYtDlpPublishesToBinAndWritesManifest() async throws {
        let payload = serveYtDlp()
        let progress = ProgressLog()
        let release = try await installer(runner()).resolveLatestRelease(.ytDlp)
        let record = try await installer(runner()).install(.ytDlp, release: release, progress: progress.append)

        XCTAssertEqual(installedData("yt-dlp"), payload)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.binDirectory.appendingPathComponent("yt-dlp").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        XCTAssertEqual(record.version, "2026.12.06")
        XCTAssertEqual(record.sha256, Self.sha256(payload))
        XCTAssertEqual(record.assetSHA256, Self.sha256(payload))
        XCTAssertEqual(record.sourceURL.absoluteString, ytAsset)
        XCTAssertEqual(record.installedAt, fixedDate)
        XCTAssertEqual(store.loadManifest().currentRecord(.ytDlp), record)
        XCTAssertNil(store.loadManifest().previousRecord(.ytDlp))
        XCTAssertTrue(stagingIsEmpty())

        let phases = progress.entries.map(\.phase)
        XCTAssertEqual(phases.first, .downloading)
        XCTAssertEqual(phases.last, .finished)
        for phase in [ComponentInstallPhase.verifying, .unpacking, .testing, .installing] {
            XCTAssertTrue(phases.contains(phase), "\(phase)")
        }
        let fractions = progress.entries.map(\.fraction)
        XCTAssertEqual(fractions, fractions.sorted(), "progress never goes backwards")
        XCTAssertEqual(fractions.last, 1)
    }

    func testUpdateKeepsPreviousVersion() async throws {
        let old = try await installOldYtDlp()
        let new = serveYtDlp(tag: "2026.12.06", payload: Data("new yt-dlp".utf8))
        let release = try await installer(runner()).resolveLatestRelease(.ytDlp)
        try await installer(runner()).install(.ytDlp, release: release)

        XCTAssertEqual(installedData("yt-dlp"), new)
        XCTAssertEqual(try Data(contentsOf: store.previousExecutableURL(for: .ytDlp)), old)
        let manifest = store.loadManifest()
        XCTAssertEqual(manifest.currentRecord(.ytDlp)?.version, "2026.12.06")
        XCTAssertEqual(manifest.previousRecord(.ytDlp)?.version, "2026.11.30")
    }

    func testInstallDenoUnpacksZipWithDitto() async throws {
        serveDeno()
        let runner = runner(versionOutput: "deno 2.9.9 (stable, release, aarch64-apple-darwin)\nv8 14\n")
        let spec = ManagedComponentSpec.deno(cpu: .arm64)
        let release = try await installer(runner).resolveLatestRelease(spec)
        let record = try await installer(runner).install(spec, release: release)

        XCTAssertEqual(installedData("deno"), Data("#!deno".utf8))
        XCTAssertEqual(record.version, "2.9.9")
        XCTAssertEqual(record.assetSHA256, Self.sha256(Data("PK fake deno zip".utf8)))
        XCTAssertEqual(record.sha256, Self.sha256(Data("#!deno".utf8)))
        let tools = runner.invocations.map { $0.0.path }
        XCTAssertEqual(tools.prefix(2), ["/usr/bin/zipinfo", "/usr/bin/ditto"])
        XCTAssertTrue(tools.last?.hasSuffix("/deno") == true, "trial run uses the staged executable")
        XCTAssertTrue(stagingIsEmpty())
    }

    // MARK: Failures leave bin/ untouched

    func testBadChecksumLeavesBinUntouched() async throws {
        _ = try await installOldYtDlp()
        serveYtDlp(checksum: String(repeating: "a", count: 64))
        try await assertInstallFails(runner: runner()) { error in
            guard case ManagedComponentError.checksumMismatch = error else { return XCTFail("\(error)") }
        }
    }

    func testRedirectToUnexpectedHostIsRefused() async throws {
        _ = try await installOldYtDlp()
        serveYtDlp(redirectTo: "https://evil.example/yt-dlp_macos")
        try await assertInstallFails(runner: runner()) { error in
            XCTAssertEqual(error as? ManagedComponentError, .httpStatus(302, self.ytAsset))
        }
    }

    func testFailedUnpackLeavesBinUntouched() async throws {
        serveDeno()
        try await assertInstallFails(runner: runner(versionOutput: "deno 2.9.9", dittoExit: 1), spec: .deno(cpu: .arm64)) { error in
            guard case ManagedComponentError.unpackFailed = error else { return XCTFail("\(error)") }
        }
    }

    func testSymlinkInZipIsRejected() async throws {
        serveDeno()
        let runner = runner(versionOutput: "deno 2.9.9", unpack: { dir in
            try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("deno").path, withDestinationPath: "/bin/sh")
        })
        try await assertInstallFails(runner: runner, spec: .deno(cpu: .arm64)) { error in
            XCTAssertEqual(error as? ManagedComponentError, .unsafeArchiveEntry("/deno"))
        }
    }

    func testEscapingZipEntryIsRejectedBeforeExtraction() async throws {
        serveDeno()
        let runner = runner(versionOutput: "deno 2.9.9", zipListing: "deno\n../../bin/evil\n")
        try await assertInstallFails(runner: runner, spec: .deno(cpu: .arm64)) { error in
            XCTAssertEqual(error as? ManagedComponentError, .unsafeArchiveEntry("../../bin/evil"))
        }
        XCTAssertFalse(runner.invocations.contains { $0.0.path == "/usr/bin/ditto" }, "never extracted")
    }

    func testZipWithExtraFilesIsRejected() async throws {
        serveDeno()
        let runner = runner(versionOutput: "deno 2.9.9", unpack: { dir in
            try Data("a".utf8).write(to: dir.appendingPathComponent("deno"))
            try Data("b".utf8).write(to: dir.appendingPathComponent("helper"))
        })
        try await assertInstallFails(runner: runner, spec: .deno(cpu: .arm64)) { error in
            XCTAssertEqual(error as? ManagedComponentError, .unexpectedArchiveContents("deno, helper"))
        }
    }

    func testTrialRunFailureLeavesBinUntouched() async throws {
        _ = try await installOldYtDlp()
        serveYtDlp()
        try await assertInstallFails(runner: runner(versionExit: 1)) { error in
            XCTAssertEqual(error as? ManagedComponentError, .trialRunFailed("exit code 1"))
        }
    }

    func testTrialRunTimeoutLeavesBinUntouched() async throws {
        serveYtDlp()
        try await assertInstallFails(runner: runner(timedOut: true)) { error in
            XCTAssertEqual(error as? ManagedComponentError, .trialRunTimedOut)
        }
    }

    func testVersionMismatchLeavesBinUntouched() async throws {
        _ = try await installOldYtDlp()
        serveYtDlp()
        try await assertInstallFails(runner: runner(versionOutput: "2026.11.30\n")) { error in
            XCTAssertEqual(error as? ManagedComponentError, .versionMismatch(expected: "2026.12.06", actual: "2026.11.30"))
        }
    }

    // MARK: Rollback

    func testRollbackRestoresPreviousAndCanBeUndone() async throws {
        let old = try await installOldYtDlp()
        let new = serveYtDlp(payload: Data("new yt-dlp".utf8))
        let release = try await installer(runner()).resolveLatestRelease(.ytDlp)
        try await installer(runner()).install(.ytDlp, release: release)

        let restored = try store.rollback(spec: .ytDlp)
        XCTAssertEqual(restored.version, "2026.11.30")
        XCTAssertEqual(installedData("yt-dlp"), old)
        XCTAssertEqual(store.loadManifest().currentRecord(.ytDlp)?.version, "2026.11.30")
        XCTAssertEqual(store.loadManifest().previousRecord(.ytDlp)?.version, "2026.12.06")
        XCTAssertEqual(try Data(contentsOf: store.previousExecutableURL(for: .ytDlp)), new)

        try store.rollback(spec: .ytDlp)
        XCTAssertEqual(installedData("yt-dlp"), new)
    }

    func testRollbackWithoutPreviousOrWithTamperedPreviousFails() async throws {
        XCTAssertThrowsError(try store.rollback(spec: .ytDlp)) {
            XCTAssertEqual($0 as? ManagedComponentStoreError, .nothingToRollBack(.ytDlp))
        }
        _ = try await installOldYtDlp()
        serveYtDlp(payload: Data("new yt-dlp".utf8))
        let release = try await installer(runner()).resolveLatestRelease(.ytDlp)
        try await installer(runner()).install(.ytDlp, release: release)
        try Data("tampered".utf8).write(to: store.previousExecutableURL(for: .ytDlp))
        XCTAssertThrowsError(try store.rollback(spec: .ytDlp)) {
            XCTAssertEqual($0 as? ManagedComponentStoreError, .previousVersionCorrupted(.ytDlp))
        }
        XCTAssertEqual(installedData("yt-dlp"), Data("new yt-dlp".utf8))
    }

    func testUnreadableManifestReadsAsEmpty() throws {
        try FileManager.default.createDirectory(at: store.rootDirectory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: store.manifestURL)
        XCTAssertEqual(store.loadManifest(), ManagedComponentsManifest())
    }

    // MARK: Manager

    private func manager(
        runner: FakeComponentRunner,
        executables: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        env: [String: String] = ["MOONGATE_IGNORE_HOMEBREW": "1", "PATH": "/nonexistent"],
        now: @escaping @Sendable () -> Date
    ) -> ComponentManager {
        let bin = store.binDirectory.path
        return ComponentManager(
            installer: installer(runner),
            locator: { ComponentLocator(environment: env, managedBinDirectory: bin, isExecutable: executables) },
            now: now,
            cpu: .arm64
        )
    }

    func testEnsureReadyInstallsThenReportsManagedStatus() async throws {
        serveYtDlp()
        let manager = manager(runner: runner(), now: { [fixedDate] in fixedDate })
        let missing = await manager.status(of: .ytDlp)
        XCTAssertEqual(missing.availability, .missing)

        let locations = try await manager.ensureReady(components: [.ytDlp])
        XCTAssertEqual(locations[.ytDlp]?.source, .appManaged)
        let status = await manager.status(of: .ytDlp)
        XCTAssertEqual(status.availability, .managed(version: "2026.12.06", path: store.binDirectory.appendingPathComponent("yt-dlp").path))
        XCTAssertEqual(status.lastCheckedAt, fixedDate)

        // Already managed: no network.
        let requests = transport.requestedURLs.count
        _ = try await manager.ensureReady(components: [.ytDlp])
        XCTAssertEqual(transport.requestedURLs.count, requests)
    }

    func testEnsureReadyFallsBackToHomebrewWhenInstallFails() async throws {
        // No release served: the metadata request 404s.
        let manager = manager(
            runner: runner(),
            executables: { $0 == "/opt/homebrew/bin/yt-dlp" },
            env: ["PATH": "/usr/bin"],
            now: { [fixedDate] in fixedDate }
        )
        let locations = try await manager.ensureReady(components: [.ytDlp])
        XCTAssertEqual(locations[.ytDlp], .init(path: "/opt/homebrew/bin/yt-dlp", source: .homebrew))
    }

    func testEnsureReadyThrowsWhenNothingIsAvailable() async {
        let manager = manager(runner: runner(), now: { [fixedDate] in fixedDate })
        do {
            try await manager.ensureReady(components: [.ytDlp])
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? ManagedComponentError, .httpStatus(404, "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest"))
        }
    }

    func testUpdateIfDueChecksAtMostOncePerDay() async throws {
        _ = try await installOldYtDlp()
        try store.recordUpdateCheck(.ytDlp, at: fixedDate)
        serveYtDlp()
        let clock = Clock(fixedDate.addingTimeInterval(3600))
        let manager = manager(runner: runner(), now: { clock.now })

        let early = await manager.updateIfDue()
        XCTAssertEqual(early[.ytDlp], .notDue)
        XCTAssertEqual(early[.deno], .notDue, "deno is not managed")
        XCTAssertEqual(installedData("yt-dlp"), Data("old yt-dlp".utf8))

        clock.now = fixedDate.addingTimeInterval(25 * 3600)
        let due = await manager.updateIfDue()
        XCTAssertEqual(due[.ytDlp], .updated(from: "2026.11.30", to: "2026.12.06"))
        XCTAssertEqual(store.loadManifest().lastChecked(.ytDlp), clock.now)

        clock.now = clock.now.addingTimeInterval(25 * 3600)
        let again = await manager.updateIfDue()
        XCTAssertEqual(again[.ytDlp], .alreadyCurrent(version: "2026.12.06"))
    }

    func testOutdatedFailureUpdatesImmediatelyDespiteRecentCheck() async throws {
        _ = try await installOldYtDlp()
        try store.recordUpdateCheck(.ytDlp, at: fixedDate)
        serveYtDlp()
        serveDeno()
        let runner = FakeComponentRunner { executable, arguments in
            switch executable.path {
            case "/usr/bin/zipinfo": return ComponentProcessResult(exitCode: 0, standardOutput: "deno\n")
            case "/usr/bin/ditto":
                try Data("#!deno".utf8).write(to: URL(fileURLWithPath: arguments[3]).appendingPathComponent("deno"))
                return ComponentProcessResult(exitCode: 0, standardOutput: "")
            default:
                let output = executable.lastPathComponent == "deno" ? "deno 2.9.9 (stable)\n" : "2026.12.06\n"
                return ComponentProcessResult(exitCode: 0, standardOutput: output)
            }
        }
        let manager = manager(runner: runner, now: { [fixedDate] in fixedDate.addingTimeInterval(60) })
        let outcomes = await manager.updateNow(after: .outdatedDownloader)
        XCTAssertEqual(outcomes[.ytDlp], .updated(from: "2026.11.30", to: "2026.12.06"))
        XCTAssertEqual(outcomes[.deno], .installed(version: "2.9.9"))
    }

    func testForceUpdateAndRollbackThroughManager() async throws {
        _ = try await installOldYtDlp()
        serveYtDlp()
        let manager = manager(runner: runner(), now: { [fixedDate] in fixedDate })
        let outcome = try await manager.forceUpdate(.ytDlp)
        XCTAssertEqual(outcome, .updated(from: "2026.11.30", to: "2026.12.06"))
        let status = await manager.status(of: .ytDlp)
        XCTAssertEqual(status.previousVersion, "2026.11.30")

        let restored = try await manager.rollback(.ytDlp)
        XCTAssertEqual(restored.version, "2026.11.30")
        XCTAssertEqual(installedData("yt-dlp"), Data("old yt-dlp".utf8))
    }

    func testConcurrentCallersShareOneInstall() async throws {
        serveYtDlp()
        let manager = manager(runner: runner(), now: { [fixedDate] in fixedDate })
        async let first = manager.forceUpdate(.ytDlp)
        async let second = manager.forceUpdate(.ytDlp)
        let results = try await [first, second]
        XCTAssertTrue(results.contains(.installed(version: "2026.12.06")))
        let assetDownloads = transport.requestedURLs.filter { $0.absoluteString == ytAsset }.count
        XCTAssertEqual(assetDownloads, 1, "the second caller joins the running install")
        XCTAssertEqual(installedData("yt-dlp"), Data("fake yt-dlp 2026.12.06".utf8))
    }

    // MARK: Env override is never installed over

    private let overrideEnv = ["MOONGATE_YTDLP_PATH": "/tools/yt-dlp", "MOONGATE_IGNORE_HOMEBREW": "1", "PATH": "/nonexistent"]
    private let overrideExecutables: @Sendable (String) -> Bool = {
        $0 == "/tools/yt-dlp" || FileManager.default.isExecutableFile(atPath: $0)
    }

    func testForceUpdateSkipsComponentWhoseOverrideIsInUse() async throws {
        let old = try await installOldYtDlp()
        serveYtDlp()
        let requestsBefore = transport.requestedURLs.count
        let manager = manager(runner: runner(), executables: overrideExecutables, env: overrideEnv, now: { [fixedDate] in fixedDate })
        let outcome = try await manager.forceUpdate(.ytDlp)
        XCTAssertEqual(outcome, .overriddenByEnvironment(path: "/tools/yt-dlp"))
        XCTAssertEqual(transport.requestedURLs.count, requestsBefore, "no network while the override is in use")
        XCTAssertEqual(installedData("yt-dlp"), old)
        let status = await manager.status(of: .ytDlp)
        XCTAssertEqual(status.availability, .external(path: "/tools/yt-dlp", source: .environmentOverride))
    }

    func testUpdateIfDueAndUpdateNowSkipOverriddenComponent() async throws {
        let old = try await installOldYtDlp()
        serveYtDlp()
        let requestsBefore = transport.requestedURLs.count
        let manager = manager(
            runner: runner(), executables: overrideExecutables, env: overrideEnv,
            now: { [fixedDate] in fixedDate.addingTimeInterval(30 * 24 * 3600) }
        )
        let due = await manager.updateIfDue()
        XCTAssertEqual(due[.ytDlp], .overriddenByEnvironment(path: "/tools/yt-dlp"))
        let urgent = await manager.updateNow(after: .outdatedDownloader)
        XCTAssertEqual(urgent[.ytDlp], .overriddenByEnvironment(path: "/tools/yt-dlp"))
        XCTAssertFalse(transport.requestedURLs.dropFirst(requestsBefore).contains {
            $0.absoluteString.contains("yt-dlp/yt-dlp")
        }, "yt-dlp is never checked or downloaded while overridden")
        XCTAssertEqual(installedData("yt-dlp"), old)
        XCTAssertNil(store.loadManifest().lastChecked(.ytDlp))
    }

    // MARK: Store: commit order and consistency

    private func stagedFile(_ id: ManagedComponentID, _ contents: String) throws -> URL {
        let dir = try store.makeStagingDirectory(for: id)
        let file = dir.appendingPathComponent(ManagedComponentSpec.spec(for: id).executableName)
        try Data(contents.utf8).write(to: file)
        return file
    }

    private func record(_ id: ManagedComponentID, _ version: String, _ contents: String) -> ManagedComponentRecord {
        ManagedComponentRecord(
            component: id,
            version: version,
            sha256: Self.sha256(Data(contents.utf8)),
            assetSHA256: Self.sha256(Data(contents.utf8)),
            sourceURL: URL(string: "https://github.com/x/y/releases/download/\(version)/a")!,
            installedAt: fixedDate
        )
    }

    func testConcurrentCommitsForDifferentComponentsKeepBothRecords() throws {
        let store = self.store!
        let other = ManagedComponentStore(rootDirectory: store.rootDirectory)
        let checkedAt = fixedDate
        for round in 0..<15 {
            let yt = try stagedFile(.ytDlp, "yt \(round)")
            let deno = try stagedFile(.deno, "deno \(round)")
            let ytRecord = record(.ytDlp, "2026.12.\(round)", "yt \(round)")
            let denoRecord = record(.deno, "2.\(round).0", "deno \(round)")
            let errors = ErrorLog()
            DispatchQueue.concurrentPerform(iterations: 4) { index in
                do {
                    switch index {
                    case 0: try store.commit(stagedExecutable: yt, spec: .ytDlp, record: ytRecord)
                    case 1: try other.commit(stagedExecutable: deno, spec: .deno(cpu: .arm64), record: denoRecord)
                    case 2: try store.recordUpdateCheck(.deno, at: checkedAt)
                    default: try other.recordUpdateCheck(.ytDlp, at: checkedAt)
                    }
                } catch {
                    errors.append(error)
                }
            }
            XCTAssertTrue(errors.entries.isEmpty, "\(errors.entries)")
            let manifest = store.loadManifest()
            XCTAssertEqual(manifest.currentRecord(.ytDlp), ytRecord, "round \(round)")
            XCTAssertEqual(manifest.currentRecord(.deno), denoRecord, "round \(round)")
            XCTAssertEqual(manifest.lastChecked(.ytDlp), checkedAt)
            XCTAssertEqual(manifest.lastChecked(.deno), checkedAt)
        }
    }

    func testPublishingTheSameBuildTwiceKeepsTheRealPreviousVersion() throws {
        let store = self.store!
        try store.commit(stagedExecutable: try stagedFile(.ytDlp, "old"), spec: .ytDlp,
                         record: record(.ytDlp, "2026.11.30", "old"))
        let newRecord = record(.ytDlp, "2026.12.06", "new")
        try store.commit(stagedExecutable: try stagedFile(.ytDlp, "new"), spec: .ytDlp, record: newRecord)
        // A second process finished downloading the same build afterwards.
        let duplicate = try stagedFile(.ytDlp, "new")
        try store.commit(stagedExecutable: duplicate, spec: .ytDlp, record: newRecord)
        let manifest = store.loadManifest()
        XCTAssertEqual(manifest.currentRecord(.ytDlp), newRecord)
        XCTAssertEqual(manifest.previousRecord(.ytDlp)?.version, "2026.11.30", "rollback still reaches the older build")
        XCTAssertFalse(FileManager.default.fileExists(atPath: duplicate.path), "the duplicate is discarded")
    }

    func testCommitWaitsForTheCrossProcessFileLock() throws {
        let store = self.store!
        try store.recordUpdateCheck(.deno, at: fixedDate) // creates <root>/.lock
        let staged = try stagedFile(.ytDlp, "new")
        let newRecord = record(.ytDlp, "1", "new")
        // Another process holding the lock = another open file description with flock(LOCK_EX).
        let fd = open(store.lockURL.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        let done = expectation(description: "commit finished")
        let errors = ErrorLog()
        DispatchQueue.global().async {
            do {
                try store.commit(stagedExecutable: staged, spec: .ytDlp, record: newRecord)
            } catch {
                errors.append(error)
            }
            done.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNil(installedData("yt-dlp"), "commit must wait while another holder has the lock")
        flock(fd, LOCK_UN)
        close(fd)
        wait(for: [done], timeout: 5)
        XCTAssertTrue(errors.entries.isEmpty, "\(errors.entries)")
        XCTAssertEqual(installedData("yt-dlp"), Data("new".utf8))
    }

    private func makeRootReadOnly() throws {
        let path = store.rootDirectory.path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
    }

    func testFailedManifestWriteRestoresTheOldBinary() async throws {
        let old = try await installOldYtDlp()
        let manifestBefore = try Data(contentsOf: store.manifestURL)
        let staged = try stagedFile(.ytDlp, "new yt-dlp")
        try makeRootReadOnly() // manifest.json can no longer be replaced; bin/ still can
        XCTAssertThrowsError(try store.commit(stagedExecutable: staged, spec: .ytDlp, record: record(.ytDlp, "2026.12.06", "new yt-dlp"))) {
            guard case ManagedComponentStoreError.commitFailed(let reason) = $0 else { return XCTFail("\($0)") }
            XCTAssertTrue(reason.contains("manifest"), reason)
        }
        XCTAssertEqual(installedData("yt-dlp"), old, "old binary restored from the kept link")
        XCTAssertEqual(try Data(contentsOf: store.manifestURL), manifestBefore)
        XCTAssertFalse(ManagedComponentStore.itemExists(store.previousExecutableURL(for: .ytDlp)))
        let hidden = try FileManager.default.contentsOfDirectory(atPath: store.previousDirectory.path)
        XCTAssertTrue(hidden.isEmpty, "\(hidden)")
    }

    func testFailedManifestWriteOnFirstInstallRemovesTheNewBinary() throws {
        try store.recordUpdateCheck(.deno, at: fixedDate)
        let staged = try stagedFile(.ytDlp, "first")
        try makeRootReadOnly()
        XCTAssertThrowsError(try store.commit(stagedExecutable: staged, spec: .ytDlp, record: record(.ytDlp, "1", "first")))
        XCTAssertNil(installedData("yt-dlp"))
        XCTAssertNil(store.loadManifest().currentRecord(.ytDlp))
    }

    func testManagedFileWithForeignChecksumIsReinstalled() async throws {
        _ = try await installOldYtDlp()
        try Data("replaced by someone".utf8).write(to: store.binDirectory.appendingPathComponent("yt-dlp"))
        serveYtDlp(tag: "2026.11.30", payload: Data("old yt-dlp".utf8))
        let manager = manager(runner: runner(versionOutput: "2026.11.30\n"), now: { [fixedDate] in fixedDate })
        let status = await manager.status(of: .ytDlp)
        XCTAssertEqual(status.availability, .managed(version: nil, path: store.binDirectory.appendingPathComponent("yt-dlp").path))

        let outcome = try await manager.forceUpdate(.ytDlp)
        XCTAssertEqual(outcome, .installed(version: "2026.11.30"), "same version, but the file did not match the manifest")
        XCTAssertEqual(installedData("yt-dlp"), Data("old yt-dlp".utf8))
        let after = await manager.status(of: .ytDlp)
        XCTAssertEqual(after.availability, .managed(version: "2026.11.30", path: store.binDirectory.appendingPathComponent("yt-dlp").path))
    }

    // MARK: Store: crash leftovers

    func testStagingCleansLeftoversOfACrashedRun() async throws {
        let current = try await installOldYtDlp()
        let fm = FileManager.default
        try fm.createDirectory(at: store.previousDirectory, withIntermediateDirectories: true)
        let staleStaging = store.stagingRootDirectory.appendingPathComponent("yt-dlp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staleStaging.appendingPathComponent("download"), withIntermediateDirectories: true)
        try Data("half".utf8).write(to: staleStaging.appendingPathComponent("download/yt-dlp_macos"))
        let otherComponent = store.stagingRootDirectory.appendingPathComponent("deno-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: otherComponent, withIntermediateDirectories: true)
        let leftovers = [
            store.previousDirectory.appendingPathComponent(".yt-dlp.incoming-\(UUID().uuidString)"),
            store.previousDirectory.appendingPathComponent(".yt-dlp.rollback-\(UUID().uuidString)"),
            store.binDirectory.appendingPathComponent(".yt-dlp.rollback-\(UUID().uuidString)"),
            store.binDirectory.appendingPathComponent(".yt-dlp.incoming-\(UUID().uuidString)"),
        ]
        for url in leftovers { try Data("stale".utf8).write(to: url) }

        let fresh = try store.makeStagingDirectory(for: .ytDlp)
        defer { store.removeStagingDirectory(fresh) }

        XCTAssertFalse(fm.fileExists(atPath: staleStaging.path))
        for url in leftovers { XCTAssertFalse(fm.fileExists(atPath: url.path), url.lastPathComponent) }
        XCTAssertTrue(fm.fileExists(atPath: otherComponent.path), "another component's staging is left alone")
        XCTAssertTrue(fm.fileExists(atPath: fresh.path))
        XCTAssertEqual(installedData("yt-dlp"), current, "the current binary is untouched")
    }

    func testStagingCleanupKeepsALiveInstallsDirectory() throws {
        let live = try store.makeStagingDirectory(for: .ytDlp)
        defer { store.removeStagingDirectory(live) }
        // A second store (as in another process) prepares the same component meanwhile.
        let other = ManagedComponentStore(rootDirectory: store.rootDirectory)
        let second = try other.makeStagingDirectory(for: .ytDlp)
        defer { other.removeStagingDirectory(second) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path), "owned by a running install")
    }

    // MARK: Store: manifest forward compatibility

    func testUnknownComponentKeyDoesNotMakeTheManifestUnreadable() throws {
        try FileManager.default.createDirectory(at: store.rootDirectory, withIntermediateDirectories: true)
        let json = """
        {
          "schemaVersion": 1,
          "futureSetting": {"a": [1, 2.5, "x", null, true]},
          "current": {
            "yt-dlp": {"component": "yt-dlp", "version": "2026.12.06", "sha256": "aa", "assetSHA256": "bb",
                       "sourceURL": "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos",
                       "installedAt": "2027-01-15T08:00:00Z"},
            "ffmpeg": {"component": "ffmpeg", "version": "8.1", "sha256": "cc", "extra": {"nested": 1}}
          },
          "previous": {"ffmpeg": {"component": "ffmpeg", "version": "8.0"}},
          "lastCheckedAt": {"ffmpeg": "2027-01-15T08:00:00.123Z", "yt-dlp": "2027-01-15T08:00:00Z"}
        }
        """
        try Data(json.utf8).write(to: store.manifestURL)
        XCTAssertEqual(store.manifestState(), .readable)
        let manifest = store.loadManifest()
        XCTAssertEqual(manifest.currentRecord(.ytDlp)?.version, "2026.12.06")
        XCTAssertNotNil(manifest.unknownCurrent["ffmpeg"])
        XCTAssertNotNil(manifest.lastChecked(.ytDlp))

        try store.recordUpdateCheck(.deno, at: fixedDate)

        let original = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
        let written = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: store.manifestURL)) as? NSDictionary)
        func entry(_ dict: NSDictionary, _ section: String, _ key: String) -> NSDictionary? {
            (dict[section] as? NSDictionary)?[key] as? NSDictionary
        }
        XCTAssertNotNil(entry(written, "current", "ffmpeg"))
        XCTAssertEqual(entry(written, "current", "ffmpeg"), entry(original, "current", "ffmpeg"))
        XCTAssertEqual(entry(written, "current", "yt-dlp"), entry(original, "current", "yt-dlp"))
        XCTAssertEqual(entry(written, "previous", "ffmpeg"), entry(original, "previous", "ffmpeg"))
        XCTAssertEqual((written["lastCheckedAt"] as? NSDictionary)?["ffmpeg"] as? String, "2027-01-15T08:00:00.123Z")
        XCTAssertEqual(written["futureSetting"] as? NSDictionary, original["futureSetting"] as? NSDictionary)
        XCTAssertEqual(store.loadManifest().lastChecked(.deno), fixedDate)
        XCTAssertTrue(store.setAsideManifestURLs().isEmpty)
    }

    func testUnparseableManifestIsMovedAsideNeverOverwritten() async throws {
        try FileManager.default.createDirectory(at: store.rootDirectory, withIntermediateDirectories: true)
        let garbage = Data("{not json".utf8)
        try garbage.write(to: store.manifestURL)
        let manager = manager(runner: runner(), now: { [fixedDate] in fixedDate })
        let before = await manager.status(of: .ytDlp)
        XCTAssertTrue(before.manifestUnreadable)
        XCTAssertNil(before.setAsideManifestPath)

        try store.recordUpdateCheck(.ytDlp, at: fixedDate)

        let aside = store.setAsideManifestURLs()
        XCTAssertEqual(aside.count, 1)
        XCTAssertTrue(aside.first?.lastPathComponent.hasPrefix("manifest.json.unreadable-") == true)
        XCTAssertEqual(aside.first.flatMap { try? Data(contentsOf: $0) }, garbage, "the unreadable file is kept byte for byte")
        XCTAssertEqual(store.manifestState(), .readable)
        XCTAssertEqual(store.loadManifest().lastChecked(.ytDlp), fixedDate)
        let after = await manager.status(of: .ytDlp)
        XCTAssertFalse(after.manifestUnreadable)
        XCTAssertEqual(after.setAsideManifestPath, aside.first?.path)
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ComponentInstallProgress] = []
    var entries: [ComponentInstallProgress] { lock.withLock { items } }
    var append: @Sendable (ComponentInstallProgress) -> Void {
        { [self] progress in lock.withLock { items.append(progress) } }
    }
}

private final class ErrorLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Error] = []
    var entries: [Error] { lock.withLock { items } }
    func append(_ error: Error) { lock.withLock { items.append(error) } }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Local-only checks of the real process runner and the real ditto/zipinfo arguments (no network).
final class ManagedComponentLocalToolsTests: XCTestCase {
    func testFoundationRunnerCapturesOutputAndTimesOut() async throws {
        let runner = FoundationComponentProcessRunner()
        let ok = try await runner.run(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo 2026.12.06; echo warn >&2"],
            timeout: 10
        )
        XCTAssertEqual(ok.exitCode, 0)
        XCTAssertEqual(ok.standardOutput, "2026.12.06\n")
        XCTAssertEqual(ok.standardError, "warn\n")
        XCTAssertFalse(ok.timedOut)

        let slow = try await runner.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.3)
        XCTAssertTrue(slow.timedOut)
        XCTAssertNotEqual(slow.exitCode, 0)
    }

    func testFoundationRunnerRethrowsTheFoundationLaunchError() async {
        let runner = FoundationComponentProcessRunner()
        do {
            _ = try await runner.run(URL(fileURLWithPath: "/nonexistent/moongate-tool"), arguments: [], timeout: 5)
            XCTFail("launching a missing file must throw")
        } catch {
            // The installer folds `String(describing: error)` into its message, so the error stays Foundation's.
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
        }
    }

    func testFoundationRunnerKeepsTheWholeStandardError() async throws {
        let runner = FoundationComponentProcessRunner()
        let result = try await runner.run(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "i=0; while [ $i -lt 700 ]; do printf '%063d\\n' $i >&2; i=$((i+1)); done"],
            timeout: 10
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardError.utf8.count, 700 * 64)
    }

    func testFoundationRunnerTimeoutSendsSIGTERMThenKillsOnlyTheProcessAfterTwoSeconds() async throws {
        let runner = FoundationComponentProcessRunner()
        let start = Date()
        // TERM is ignored, so only the SIGKILL 2 s later ends it; the background child is not in scope.
        let result = try await runner.run(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; sleep 20 >/dev/null 2>&1 & echo $!; while :; do sleep 0.05; done"],
            timeout: 0.3
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.exitCode, SIGKILL)
        XCTAssertGreaterThanOrEqual(elapsed, 2.2)
        XCTAssertLessThan(elapsed, 6)
        let child = try XCTUnwrap(Int32(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(child, 0), 0, "the child must survive a process-only kill")
        kill(child, SIGKILL)
    }

    func testFoundationRunnerTermEndsACooperativeProcess() async throws {
        let runner = FoundationComponentProcessRunner()
        let start = Date()
        let result = try await runner.run(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap 'echo got-term; exit 7' TERM; while :; do sleep 0.05; done"],
            timeout: 0.3
        )
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertEqual(result.standardOutput, "got-term\n")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testFoundationRunnerReturnsWhenAGrandchildKeepsThePipeOpen() async throws {
        let runner = FoundationComponentProcessRunner()
        let start = Date()
        let result = try await runner.run(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 60 & echo $!; exit 0"],
            timeout: 30
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertFalse(result.timedOut)
        XCTAssertLessThan(elapsed, FoundationComponentProcessRunner.eofGrace + 5)
        let child = try XCTUnwrap(Int32(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)))
        kill(child, SIGKILL)
    }

    func testFoundationRunnerIgnoresTaskCancellation() async throws {
        let runner = FoundationComponentProcessRunner()
        let task = Task {
            try await runner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 0.5; echo done"], timeout: 10)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        // The installer checks cancellation between steps; a started run always finishes.
        let result = try await task.value
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput, "done\n")
        XCTAssertFalse(result.timedOut)
    }

    func testRealZipinfoAndDittoUnpackSingleExecutable() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ditto-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho deno 2.9.9\n".utf8).write(to: source.appendingPathComponent("deno"))
        let zip = root.appendingPathComponent("deno.zip")
        let runner = FoundationComponentProcessRunner()
        let create = try await runner.run(
            ManagedComponentInstaller.dittoURL,
            arguments: ["-c", "-k", source.appendingPathComponent("deno").path, zip.path],
            timeout: 30
        )
        XCTAssertEqual(create.exitCode, 0)

        let listing = try await runner.run(ManagedComponentInstaller.zipinfoURL, arguments: ["-1", zip.path], timeout: 30)
        XCTAssertEqual(listing.exitCode, 0)
        // A Mac-made zip may also list an AppleDouble "._deno"; ditto folds it back into xattrs,
        // so the extracted tree still holds exactly one file.
        XCTAssertTrue(listing.standardOutput.split(whereSeparator: \.isNewline).contains("deno"))

        let payload = root.appendingPathComponent("payload", isDirectory: true)
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        let extract = try await runner.run(
            ManagedComponentInstaller.dittoURL,
            arguments: ["-x", "-k", zip.path, payload.path],
            timeout: 30
        )
        XCTAssertEqual(extract.exitCode, 0)
        let executable = try ManagedComponentInstaller.singleExecutable(in: payload, named: "deno")
        XCTAssertEqual(executable.lastPathComponent, "deno")
    }
}
#endif
