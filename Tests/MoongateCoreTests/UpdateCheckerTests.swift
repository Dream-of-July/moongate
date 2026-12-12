import XCTest
@testable import MoongateCore

final class UpdateCheckerTests: XCTestCase {

    /// The pre-Sparkle self-installer (GitHub release lookup, .pkg install, its error case)
    /// must not come back in the macOS sources. Component downloads are a separate path.
    func testNoSelfManagedMacInstallFlowRemains() throws {
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: packageRoot().appendingPathComponent("Sources/MoongateCore/UpdateChecker.swift").path
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: packageRoot().appendingPathComponent("make-pkg.sh").path))
        let models = try read("Sources", "MoongateCore", "Models.swift")
        XCTAssertFalse(models.contains("case updateFailed"))
        for parts in [["Sources", "Moongate", "UpdateService.swift"], ["Sources", "Moongate", "UpdateBadgeState.swift"],
                      ["Sources", "Moongate", "UpdateTaskBlock.swift"]] {
            let source = try parts.reduce(packageRoot()) { $0.appendingPathComponent($1) }
            let text = try String(contentsOf: source)
            for marker in ["latestMacUpdate", "isTrustedPackageURL", "browser_download_url", ".pkg", "productbuild"] {
                XCTAssertFalse(text.contains(marker), "\(parts.last!) still mentions \(marker)")
            }
        }
    }

    func testMacUpdaterUsesSparkleInsteadOfSelfManagedInstaller() throws {
        let source = try read("Sources", "Moongate", "UpdateService.swift")

        XCTAssertTrue(source.contains("import Sparkle"))
        XCTAssertTrue(source.contains("SPUStandardUpdaterController"))
        XCTAssertTrue(source.contains("SPUStandardUserDriverDelegate"))
        XCTAssertTrue(source.contains("userDriverDelegate: self"))
        XCTAssertTrue(source.contains("standardUserDriverWillShowModalAlert"))
        XCTAssertTrue(source.contains("prepareForUpdateUI?()"))
        XCTAssertTrue(source.contains("updaterController.checkForUpdates(nil)"))
        XCTAssertTrue(source.contains("blockInstallDueToOpenTasks"))
        // UPDATE-MAC-001：移除实为 no-op 的「静默检查」（silent=true 直接 return），改为依赖 Sparkle 调度。
        XCTAssertFalse(source.contains("func check(silent:"))
        XCTAssertFalse(source.contains("guard !silent"))
        XCTAssertFalse(source.contains("pkgutil"))
        XCTAssertFalse(source.contains("spctl"))
        XCTAssertFalse(source.contains("URLSession"))
        XCTAssertFalse(source.contains("NSWorkspace.shared.open(packageURL)"))
        XCTAssertFalse(source.contains("NSApp.terminate"))
        XCTAssertFalse(source.contains("attachDMG"))
    }

    func testSparkleDependencyAndBundleConfigurationArePresent() throws {
        let package = try read("Package.swift")
        let buildScript = try read("build.sh")
        let publicKey = try read("sparkle-public-ed-key.txt").trimmingCharacters(in: .whitespacesAndNewlines)

        XCTAssertTrue(package.contains("https://github.com/sparkle-project/Sparkle"))
        XCTAssertTrue(package.contains("from: \"2.6.0\""))
        XCTAssertTrue(package.contains(".product(name: \"Sparkle\", package: \"Sparkle\")"))
        XCTAssertTrue(buildScript.contains("Sparkle.framework"))
        XCTAssertTrue(buildScript.contains("SUFeedURL"))
        XCTAssertTrue(buildScript.contains("https://dream-of-july.github.io/moongate/appcast.xml"))
        XCTAssertTrue(buildScript.contains("SUPublicEDKey"))
        XCTAssertTrue(buildScript.contains("SUEnableAutomaticChecks"))
        XCTAssertTrue(buildScript.contains("SUAutomaticallyUpdate"))
        XCTAssertTrue(buildScript.contains("SUVerifyUpdateBeforeExtraction"))
        XCTAssertTrue(buildScript.contains("<string>$APP_BUILD_NUMBER</string>"))
        XCTAssertEqual(publicKey.count, 44)
    }

    func testSparkleReleaseScriptsUseZipAndAppcastSigning() throws {
        let zipScript = try read("make-sparkle-zip.sh")
        let appcastScript = try read("make-appcast.sh")
        let dmgScript = try read("make-dmg.sh")

        XCTAssertTrue(zipScript.contains("ditto -c -k --sequesterRsrc --keepParent"))
        XCTAssertTrue(zipScript.contains("MOONGATE_BUILD_NUMBER"))
        XCTAssertTrue(zipScript.contains("Moongate-macOS-v$VERSION.zip"))
        XCTAssertTrue(appcastScript.contains("sign_update"))
        XCTAssertTrue(appcastScript.contains("sparkle:edSignature"))
        XCTAssertTrue(appcastScript.contains("sparkle:version"))
        XCTAssertTrue(appcastScript.contains("sparkle:shortVersionString"))
        XCTAssertTrue(appcastScript.contains("docs/appcast.xml"))
        XCTAssertTrue(dmgScript.contains("make-sparkle-zip.sh"))
    }

    private func read(_ parts: String...) throws -> String {
        try String(contentsOf: parts.reduce(packageRoot()) { $0.appendingPathComponent($1) })
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
