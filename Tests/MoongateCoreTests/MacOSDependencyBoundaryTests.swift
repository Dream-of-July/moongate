@testable import Moongate
@testable import MoongateCore
import XCTest

final class MacOSDependencyBoundaryTests: XCTestCase {
    func testDependencySetupSideEffectButtonsExposeHelpAndAccessibilityHints() throws {
        let source = try dependencySetupSource()
        let sheet = try XCTUnwrap(sourceSlice(
            from: "struct DependencySetupSheet: View {",
            to: "private func dependencyErrorText",
            in: source
        ))

        XCTAssertTrue(sheet.contains("@EnvironmentObject private var localizer: Localizer"))

        let openBrewButton = try XCTUnwrap(functionBody(prefix: "private var openBrewButton", in: sheet))
        XCTAssertTrue(openBrewButton.contains("URL(string: brewHomepage)"))
        XCTAssertTrue(sheet.contains("case .en: return \"https://brew.sh/\""), "英文界面不该被带到中文页面")
        XCTAssertTrue(openBrewButton.contains("NSWorkspace.shared.open(url)"))
        assertButtonCopy(
            openBrewButton,
            helpExpression: "localizer.t(L.Dependency.openBrewHelp)",
            hintExpression: "localizer.t(L.Dependency.openBrewHint)"
        )

        let refreshButton = try XCTUnwrap(functionBody(prefix: "private var refreshButton", in: sheet))
        XCTAssertTrue(refreshButton.contains("installer.refresh()"))
        XCTAssertTrue(refreshButton.contains("model.components.refreshStatuses()"))
        XCTAssertTrue(refreshButton.contains(".disabled(installer.isRunning"))
        assertButtonCopy(
            refreshButton,
            helpExpression: "localizer.t(L.Dependency.refreshHelp)",
            hintExpression: "localizer.t(L.Dependency.refreshHint)"
        )

        let installButton = try XCTUnwrap(functionBody(prefix: "private var installButton", in: sheet))
        XCTAssertTrue(installButton.contains("installer.install()"))
        XCTAssertTrue(installButton.contains(".disabled(installer.isRunning)"))
        assertButtonCopy(
            installButton,
            helpExpression: "localizer.t(L.Dependency.installHelp)",
            hintExpression: "localizer.t(L.Dependency.installHint)"
        )

        // Homebrew install only from its button; the sheet has no Homebrew update any more.
        XCTAssertEqual(sheet.components(separatedBy: "installer.install()").count - 1, 1)
        XCTAssertFalse(sheet.contains("installer.update()"))
        XCTAssertEqual(sheet.components(separatedBy: ".buttonStyle(.borderedProminent)").count - 1, 3,
                       "完成 / 安装 / 去官网三选一，任何时候只显示一个主按钮")
        let primary = try XCTUnwrap(functionBody(prefix: "private var primaryButton", in: sheet))
        XCTAssertTrue(primary.contains("if !installer.hasChecked || installer.allInstalled {"))
        XCTAssertTrue(primary.contains("} else if installer.brewAvailable {"))

        XCTAssertFalse(sheet.contains("installer.installOptional(component)"))
        XCTAssertFalse(sheet.contains("model.openLocalASRSettings()"))
        XCTAssertFalse(sheet.contains("whisper-cli"))
    }

    func testDependencySetupCloseButtonOnlyAppearsToCancelARunningInstall() throws {
        let source = try dependencySetupSource()

        let closeButton = try XCTUnwrap(functionBody(prefix: "private var closeButton", in: source))
        XCTAssertTrue(closeButton.contains("localizer.t(L.Dependency.cancelInstallAndClose)"))
        XCTAssertTrue(closeButton.contains("installer.cancel()"))
        XCTAssertTrue(closeButton.contains("close()"))
        XCTAssertTrue(closeButton.contains(".help(localizer.t(L.Dependency.closeRunningHelp))"))
        XCTAssertTrue(closeButton.contains(".accessibilityHint(localizer.t(L.Dependency.closeRunningHelp))"))
        // Spec 2.27 / §6 12: every sheet has a cancel action, the running install's
        // "cancel install and close" too (its label says what Esc does).
        XCTAssertTrue(closeButton.contains(".keyboardShortcut(.cancelAction)"))
        let close = try XCTUnwrap(functionBody(prefix: "private func close()", in: source))
        XCTAssertTrue(close.contains("model.closeDependencySetup()"), "from the main window it closes the main window's sheet")
        XCTAssertTrue(close.contains("onClose()"), "from Settings, Settings closes its own sheet")
        XCTAssertFalse(closeButton.contains("installer.install()"))
        XCTAssertFalse(closeButton.contains("NSWorkspace.shared.open"))

        let bar = try XCTUnwrap(functionBody(prefix: "private var actionBar", in: source))
        XCTAssertTrue(bar.contains("if installer.isRunning {\n                closeButton"))
    }

    /// Something missing and nothing installing: the primary button is Install or brew.sh,
    /// so without Cancel the sheet could not be closed, not even with Esc.
    func testDependencySetupOffersCancelWhenSomethingIsMissingAndNothingInstalls() throws {
        let source = try dependencySetupSource()
        let bar = try XCTUnwrap(functionBody(prefix: "private var actionBar", in: source))
        XCTAssertTrue(bar.contains("} else if showsCancel {\n                cancelButton"))
        let shows = try XCTUnwrap(functionBody(prefix: "private var showsCancel", in: source))
        XCTAssertTrue(shows.contains("installer.hasChecked && !installer.allInstalled"))
        let cancel = try XCTUnwrap(functionBody(prefix: "private var cancelButton", in: source))
        XCTAssertTrue(cancel.contains("localizer.t(L.Common.cancel)"))
        XCTAssertTrue(cancel.contains("close()"))
        XCTAssertTrue(cancel.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertFalse(cancel.contains("installer.cancel()"), "Nothing is installing when it shows")
    }

    /// yt-dlp and deno belong to the app now: Homebrew never installs, upgrades or
    /// uninstalls them, and nothing curls an installer script.
    func testHomebrewOnlyEverInstallsFfmpeg() throws {
        let source = try dependencySetupSource()
        XCTAssertTrue(source.contains("static let appManagedComponentIDs: Set<String> = Set(ManagedComponentID.allCases.map(\\.rawValue))"))
        let homebrew = try XCTUnwrap(functionBody(prefix: "var homebrewComponents", in: source))
        XCTAssertTrue(homebrew.contains("!Self.appManagedComponentIDs.contains($0.id)"))
        let missing = try XCTUnwrap(functionBody(prefix: "var missingRequired", in: source))
        XCTAssertTrue(missing.contains("homebrewComponents"))
        let install = try XCTUnwrap(functionBody(prefix: "func install()", in: source))
        XCTAssertTrue(install.contains("missingRequired.map(\\.formula)"))
        XCTAssertTrue(install.contains("Self.installSpec(brew: brew, formulas: formulas)"))

        for gone in ["\"upgrade\"", "\"uninstall\"", "func update()", "func uninstall(", "updatePlan", "/usr/bin/curl", "\"curl\""] {
            XCTAssertFalse(source.contains(gone), gone)
        }
        let refresh = try XCTUnwrap(functionBody(prefix: "func refresh() async", in: source))
        XCTAssertFalse(refresh.contains("Process("), "体检只看本机，不运行 Homebrew")

        let sheet = try XCTUnwrap(sourceSlice(
            from: "struct DependencySetupSheet: View {",
            to: "private func dependencyErrorText",
            in: source
        ))
        // yt-dlp / deno look after themselves: their version, check now and roll back are in
        // Settings > Storage > Details…, not in the ffmpeg install sheet.
        XCTAssertFalse(sheet.contains("ManagedComponentRows("))
        let details = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/Components/DownloadComponentRows.swift"))
        let detailsSheet = try XCTUnwrap(sourceSlice(from: "struct ComponentDetailsSheet: View {", to: "\n}\n", in: details))
        XCTAssertTrue(detailsSheet.contains("ManagedComponentRows(service: service)"),
                      "yt-dlp / deno rows: managed version, source, check now and roll back")
        XCTAssertTrue(sheet.contains("ForEach(installer.homebrewComponents)"))
        XCTAssertFalse(sheet.contains(".task { installer.install"), "打开窗口不会自动安装")
    }

    /// What Homebrew is actually asked to do: `brew install` with the missing Homebrew formulas
    /// (ffmpeg) and nothing else, even when yt-dlp and deno are missing too.
    @MainActor
    func testHomebrewInstallCommandOnlyNamesTheMissingFfmpegFormula() {
        let installer = DependencyInstaller()
        installer.components = DependencySetup.components(
            ytDlpInstalled: false, subtitleRendererFfmpegInstalled: false, jsRuntimeInstalled: false
        )
        let formulas = installer.missingRequired.map(\.formula)
        XCTAssertEqual(formulas, ["ffmpeg-full"])

        let spec = DependencyInstaller.installSpec(
            brew: "/opt/homebrew/bin/brew", formulas: formulas, environment: ["HOME": "/Users/me", "PATH": "/usr/bin"]
        )
        XCTAssertEqual(spec.executable.path, "/opt/homebrew/bin/brew")
        XCTAssertEqual(spec.arguments, ["install", "ffmpeg-full"])
        XCTAssertEqual(spec.environment?["PATH"], "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        XCTAssertEqual(spec.environment?["HOMEBREW_NO_ENV_HINTS"], "1")
        XCTAssertEqual(spec.environment?["HOME"], "/Users/me")

        // The install runs on ProcessRunner: a silent brew is stopped, a cancel reaches its children.
        let options = DependencyInstaller.installOptions
        XCTAssertEqual(options.lineStreams, [.stdout, .stderr])
        XCTAssertNotNil(options.stallTimeout)
        XCTAssertNil(options.timeout, "an install has no fixed length")
        XCTAssertEqual(options.stopPolicy, .terminateThenKill(grace: 5, scope: .tree))
    }

    func testDependencySetupSheetExposesAccessibleStatusSemantics() throws {
        let source = try dependencySetupSource()

        let componentRowBody = try XCTUnwrap(functionBody(prefix: "private func componentRow", in: source))
        XCTAssertTrue(componentRowBody.contains("componentStatusIcon(component)"))
        XCTAssertTrue(componentRowBody.contains(".accessibilityElement(children: .combine)"))
        XCTAssertTrue(componentRowBody.contains(".accessibilityLabel(componentAccessibilityLabel(component))"))
        XCTAssertTrue(componentRowBody.contains(".accessibilityValue(componentStatusText(component))"))
        XCTAssertFalse(componentRowBody.contains("installOptional"))

        let helperBody = try XCTUnwrap(
            functionBody(prefix: "private func componentAccessibilityLabel", in: source)
        )
        XCTAssertTrue(helperBody.contains("component.id"))
        XCTAssertTrue(helperBody.contains("componentPurposeText(component)"))
        XCTAssertTrue(helperBody.contains("localizer.t(L.Dependency.componentAccessibilityLabel"))

        let purposeBody = try XCTUnwrap(functionBody(prefix: "private func componentPurposeText", in: source))
        XCTAssertTrue(purposeBody.contains("case \"ffmpeg\": return localizer.t(L.Dependency.purposeFfmpeg)"))

        let logBody = try XCTUnwrap(functionBody(prefix: "private var installLog", in: source))
        XCTAssertTrue(logBody.contains(".accessibilityLabel(localizer.t(L.Dependency.logAccessibility))"))

        let progressBody = try XCTUnwrap(functionBody(prefix: "private var installProgress", in: source))
        XCTAssertTrue(progressBody.contains("localizer.t(L.Dependency.installing)"))
        XCTAssertTrue(progressBody.contains("localizer.t(L.Dependency.installingMissingAccessibility)"))

        let checkingBody = try XCTUnwrap(functionBody(prefix: "private var checkingRow", in: source))
        XCTAssertTrue(checkingBody.contains(".accessibilityLabel(localizer.t(L.Dependency.checkingAccessibility))"))

        // 失败原因以文字说明，不只靠颜色或图标。
        let activityBody = try XCTUnwrap(functionBody(prefix: "private var activitySection", in: source))
        XCTAssertTrue(activityBody.contains("if let errorText = dependencyErrorText(installer.error)"))
        XCTAssertTrue(activityBody.contains("Text(errorText)"))
    }

    private func dependencySetupSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Moongate")
            .appendingPathComponent("DependencySetupView.swift"))
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func functionBody(prefix: String, in source: String) -> String? {
        guard let declaration = source.range(of: prefix) else { return nil }
        guard let openingBrace = source[declaration.lowerBound...].firstIndex(of: "{") else { return nil }

        var depth = 0
        var cursor = openingBrace
        while cursor < source.endIndex {
            switch source[cursor] {
            case "{":
                depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    return String(source[openingBrace...cursor])
                }
            default:
                break
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    private func sourceSlice(from marker: String, to endMarker: String, in source: String) -> String? {
        guard let start = source.range(of: marker) else { return nil }
        guard let end = source[start.upperBound...].range(of: endMarker) else { return nil }
        return String(source[start.lowerBound..<end.lowerBound])
    }

    private func assertButtonCopy(
        _ source: String,
        helpExpression: String,
        hintExpression: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(
            source.contains(".help(\(helpExpression))"),
            "Expected button source to expose help expression: \(helpExpression)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            source.contains(".accessibilityHint(\(hintExpression))"),
            "Expected button source to expose accessibility hint expression: \(hintExpression)",
            file: file,
            line: line
        )
    }
}
