@testable import MoongateCore
import XCTest

final class DependencySetupTests: XCTestCase {
    func testFfmpegDependencyUsesFullBuildForSubtitleBurning() {
        let components = DependencySetup.components(
            ytDlpInstalled: true,
            subtitleRendererFfmpegInstalled: false,
            jsRuntimeInstalled: true
        )

        let ffmpeg = components.first { $0.id == "ffmpeg" }
        XCTAssertEqual(ffmpeg?.formula, "ffmpeg-full")
        XCTAssertEqual(ffmpeg?.isInstalled, false)
        XCTAssertEqual(ffmpeg?.isRequired, true)
    }

    func testNeedsSetupFollowsSharedMissingRequiredComponentList() {
        let ready = DependencySetup.components(
            ytDlpInstalled: true,
            subtitleRendererFfmpegInstalled: true,
            jsRuntimeInstalled: true
        )
        let missingDeno = DependencySetup.components(
            ytDlpInstalled: true,
            subtitleRendererFfmpegInstalled: true,
            jsRuntimeInstalled: false
        )

        XCTAssertFalse(DependencySetup.needsSetup(ready))
        XCTAssertTrue(DependencySetup.needsSetup(missingDeno))
        XCTAssertEqual(DependencySetup.missingRequired(from: missingDeno).map(\.id), ["deno"])
        XCTAssertEqual(DependencySetup.missingOptional(from: missingDeno).map(\.id), [])
    }

    func testDependencySetupOnlyContainsRequiredDownloadChainComponents() {
        let components = DependencySetup.components(
            ytDlpInstalled: true,
            subtitleRendererFfmpegInstalled: true,
            jsRuntimeInstalled: true
        )

        XCTAssertEqual(components.map(\.id), ["yt-dlp", "ffmpeg", "deno"])
        XCTAssertEqual(components.map(\.isRequired), [true, true, true])
        XCTAssertFalse(components.contains { $0.id == "whisper-cli" })
        XCTAssertFalse(DependencySetup.needsSetup(components))
        XCTAssertEqual(DependencySetup.missingOptional(from: components).map(\.id), [])
    }

    func testBurnerSkipsFfmpegWithoutSubtitleRenderer() {
        let chosen = FFmpegBurner.locateSubtitleRendererFFmpeg(
            candidates: ["/opt/homebrew/bin/ffmpeg", "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg"],
            environment: [:],
            fileIsExecutable: { _ in true },
            supportsSubtitleRendering: { path in path.contains("ffmpeg-full") }
        )

        XCTAssertEqual(chosen, "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg")
    }
    // MARK: - 更新组件

    private func installedComponents(
        ytDlpPath: String? = "/opt/homebrew/bin/yt-dlp",
        jsRuntimePath: String? = "/opt/homebrew/bin/deno"
    ) -> [DependencySetup.Component] {
        DependencySetup.components(
            ytDlpInstalled: ytDlpPath != nil,
            subtitleRendererFfmpegInstalled: true,
            jsRuntimeInstalled: jsRuntimePath != nil,
            ytDlpPath: ytDlpPath,
            subtitleRendererFfmpegPath: "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg",
            jsRuntimePath: jsRuntimePath
        )
    }

    func testHomebrewKegIsReadFromTheResolvedCellarPath() {
        XCTAssertEqual(
            DependencySetup.homebrewKeg(inResolvedPath: "/opt/homebrew/Cellar/yt-dlp/2025.10.22/bin/yt-dlp"),
            DependencySetup.HomebrewKeg(formula: "yt-dlp", version: "2025.10.22")
        )
        XCTAssertEqual(
            DependencySetup.homebrewKeg(inResolvedPath: "/usr/local/Cellar/ffmpeg-full/7.1_2/bin/ffmpeg"),
            DependencySetup.HomebrewKeg(formula: "ffmpeg-full", version: "7.1_2")
        )
        XCTAssertNil(DependencySetup.homebrewKeg(inResolvedPath: "/usr/local/bin/yt-dlp"), "自己下载的独立版不归 Homebrew 管")
        XCTAssertNil(DependencySetup.homebrewKeg(inResolvedPath: "/Users/me/.local/bin/yt-dlp"))
        XCTAssertNil(DependencySetup.homebrewKeg(inResolvedPath: "/opt/homebrew/Cellar/yt-dlp"))
    }

    func testUpdatePlanTargetsOnlyHomebrewManagedLinkAnalysisComponents() {
        let components = installedComponents()
        let resolved: [String: String] = [
            "/opt/homebrew/bin/yt-dlp": "/opt/homebrew/Cellar/yt-dlp/2025.01.01/bin/yt-dlp",
            "/opt/homebrew/bin/deno": "/opt/homebrew/Cellar/deno/2.1.0/bin/deno",
            "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg": "/opt/homebrew/Cellar/ffmpeg-full/7.1/bin/ffmpeg",
        ]
        let kegs = DependencySetup.homebrewKegs(for: components) { resolved[$0] ?? $0 }
        XCTAssertEqual(kegs["ffmpeg"]?.formula, "ffmpeg-full")

        let plan = DependencySetup.updatePlan(for: components, kegs: kegs, brewAvailable: true)
        XCTAssertEqual(plan.formulas, ["yt-dlp", "deno"], "解析失败只更新下载器和脚本运行环境，不顺带升级 ffmpeg")
        XCTAssertEqual(plan.unmanagedComponentIDs, [])
        XCTAssertTrue(plan.canUpdate)
    }

    func testUpdatePlanSendsNonHomebrewComponentsToManualInstructions() {
        let components = installedComponents(ytDlpPath: "/usr/local/bin/yt-dlp")
        let kegs: [String: DependencySetup.HomebrewKeg] = [
            "deno": DependencySetup.HomebrewKeg(formula: "deno", version: "2.1.0"),
        ]

        let plan = DependencySetup.updatePlan(for: components, kegs: kegs, brewAvailable: true)
        XCTAssertEqual(plan.formulas, ["deno"])
        XCTAssertEqual(plan.unmanagedComponentIDs, ["yt-dlp"])

        let noBrew = DependencySetup.updatePlan(for: components, kegs: kegs, brewAvailable: false)
        XCTAssertEqual(noBrew.formulas, [])
        XCTAssertEqual(noBrew.unmanagedComponentIDs, ["yt-dlp", "deno"])
        XCTAssertFalse(noBrew.canUpdate, "没有 Homebrew 时不给一个按不动的更新按钮")
    }

    func testUpdatePlanUsesTheRealRuntimeFormulaAndSkipsMissingComponents() {
        let components = installedComponents(jsRuntimePath: "/opt/homebrew/bin/node")
        let kegs: [String: DependencySetup.HomebrewKeg] = [
            "deno": DependencySetup.HomebrewKeg(formula: "node", version: "22.1.0"),
        ]
        XCTAssertEqual(
            DependencySetup.updatePlan(for: components, kegs: kegs, brewAvailable: true).formulas,
            ["node"],
            "脚本运行环境是 node 时升级 node，不凭空装 deno"
        )

        let missingYtDlp = installedComponents(ytDlpPath: nil)
        let plan = DependencySetup.updatePlan(for: missingYtDlp, kegs: [:], brewAvailable: true)
        XCTAssertFalse(plan.formulas.contains("yt-dlp"), "缺的组件走安装，不走更新")
        XCTAssertFalse(plan.unmanagedComponentIDs.contains("yt-dlp"))
    }

    func testUpdateOutcomeCountsOnlyARealVersionChange() {
        let old: [String: DependencySetup.HomebrewKeg] = [
            "yt-dlp": DependencySetup.HomebrewKeg(formula: "yt-dlp", version: "2025.01.01"),
        ]
        let upgraded: [String: DependencySetup.HomebrewKeg] = [
            "yt-dlp": DependencySetup.HomebrewKeg(formula: "yt-dlp", version: "2025.10.22"),
        ]

        XCTAssertEqual(
            DependencySetup.updateOutcome(status: 0, formulas: ["yt-dlp"], kegsBefore: old, kegsAfter: upgraded, log: ""),
            .updated
        )
        XCTAssertEqual(
            DependencySetup.updateOutcome(
                status: 0, formulas: ["yt-dlp"], kegsBefore: old, kegsAfter: old,
                log: "Warning: yt-dlp 2025.01.01 already installed"
            ),
            .alreadyCurrent
        )
        XCTAssertEqual(
            DependencySetup.updateOutcome(
                status: 1, formulas: ["yt-dlp"], kegsBefore: old, kegsAfter: old,
                log: "Warning: yt-dlp 2025.01.01 already installed\n"
            ),
            .alreadyCurrent,
            "「已经是最新」的非零退出不算失败"
        )
        XCTAssertEqual(
            DependencySetup.updateOutcome(
                status: 1, formulas: ["yt-dlp"], kegsBefore: old, kegsAfter: old,
                log: "Error: Failed to download resource \"yt-dlp\"\n"
            ),
            .failed(1)
        )
        XCTAssertEqual(
            DependencySetup.updateOutcome(status: 15, formulas: ["yt-dlp"], kegsBefore: old, kegsAfter: old, log: ""),
            .failed(15),
            "取消的更新不算成功"
        )
    }

    func testComponentRecoveryRetriesOutdatedLinksOnlyAfterASuccessfulUpdate() {
        XCTAssertFalse(
            DependencySetup.componentRecoverySucceeded(
                needsUpdate: true, updateSucceeded: false, requiredComponentsPresent: true
            ),
            "组件都在但没有更新：关闭窗口不能自动重试同一个旧组件"
        )
        XCTAssertTrue(
            DependencySetup.componentRecoverySucceeded(
                needsUpdate: true, updateSucceeded: true, requiredComponentsPresent: true
            )
        )
        XCTAssertFalse(
            DependencySetup.componentRecoverySucceeded(
                needsUpdate: true, updateSucceeded: true, requiredComponentsPresent: false
            )
        )
        XCTAssertTrue(
            DependencySetup.componentRecoverySucceeded(
                needsUpdate: false, updateSucceeded: false, requiredComponentsPresent: true
            ),
            "缺组件的修复仍然只看是否装齐"
        )
        XCTAssertFalse(
            DependencySetup.componentRecoverySucceeded(
                needsUpdate: false, updateSucceeded: false, requiredComponentsPresent: false
            )
        )
    }

    /// yt-dlp enables only deno by default, so a Mac with just node still needs the component.
    func testNodeAloneDoesNotCountAsTheScriptRuntime() {
        let nodeOnly = DependencySetup.check { $0 == "node" ? "/usr/local/bin/node" : nil }
        XCTAssertEqual(nodeOnly.first { $0.id == "deno" }?.isInstalled, false)

        let withDeno = DependencySetup.check { $0 == "deno" ? "/opt/homebrew/bin/deno" : nil }
        XCTAssertEqual(withDeno.first { $0.id == "deno" }?.isInstalled, true)
    }
}
