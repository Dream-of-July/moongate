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
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ComponentInstallProgress] = []
    var entries: [ComponentInstallProgress] { lock.withLock { items } }
    var append: @Sendable (ComponentInstallProgress) -> Void {
        { [self] progress in lock.withLock { items.append(progress) } }
    }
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
