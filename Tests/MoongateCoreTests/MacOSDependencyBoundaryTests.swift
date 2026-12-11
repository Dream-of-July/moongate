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

        let updateButton = try XCTUnwrap(functionBody(prefix: "private var updateButton", in: sheet))
        XCTAssertTrue(updateButton.contains("installer.update()"))
        XCTAssertTrue(updateButton.contains(".disabled(installer.isRunning)"))
        assertButtonCopy(
            updateButton,
            helpExpression: "localizer.t(L.Dependency.updateHelp)",
            hintExpression: "localizer.t(L.Dependency.updateHint)"
        )
        let secondaryUpdate = try XCTUnwrap(functionBody(prefix: "private var secondaryUpdateButton", in: sheet))
        XCTAssertTrue(secondaryUpdate.contains("installer.update()"))
        XCTAssertFalse(secondaryUpdate.contains(".borderedProminent"), "平时的更新入口不抢主按钮")
        assertButtonCopy(
            secondaryUpdate,
            helpExpression: "localizer.t(L.Dependency.updateHelp)",
            hintExpression: "localizer.t(L.Dependency.updateHint)"
        )

        // 安装、更新只会由对应按钮触发：打开窗口、刷新、关闭都不会安装或更新任何东西。
        XCTAssertEqual(sheet.components(separatedBy: "installer.install()").count - 1, 1)
        XCTAssertEqual(sheet.components(separatedBy: "installer.update()").count - 1, 2)
        XCTAssertEqual(sheet.components(separatedBy: ".buttonStyle(.borderedProminent)").count - 1, 4,
                       "完成 / 安装 / 去官网 / 更新四选一，任何时候只显示一个主按钮")
        let primary = try XCTUnwrap(functionBody(prefix: "private var primaryButton", in: sheet))
        XCTAssertTrue(primary.contains("} else if !installer.allInstalled {"), "缺组件时先装齐")
        XCTAssertTrue(primary.contains("if installer.brewAvailable {"))
        XCTAssertTrue(primary.contains("} else if offersPrimaryUpdate {"))
        let offersUpdate = try XCTUnwrap(functionBody(prefix: "private var offersPrimaryUpdate", in: sheet))
        XCTAssertTrue(offersUpdate.contains("isUpdateRecovery"), "只有因组件过旧打开时，更新才是主按钮")
        XCTAssertTrue(offersUpdate.contains("case .updated, .alreadyCurrent:"))

        XCTAssertFalse(sheet.contains("installer.installOptional(component)"))
        XCTAssertFalse(sheet.contains("model.openLocalASRSettings()"))
        XCTAssertFalse(sheet.contains("localizer.t(L.Dependency.installOptional)"))
        XCTAssertFalse(sheet.contains("localizer.t(L.Dependency.configureOptional)"))
        XCTAssertFalse(sheet.contains("whisper-cli"))
    }

    func testDependencySetupCloseButtonExplainsInstallCancellationScope() throws {
        let source = try dependencySetupSource()

        let closeButton = try XCTUnwrap(functionBody(prefix: "private var closeButton", in: source))
        XCTAssertTrue(closeButton.contains("Text(closeButtonTitle)"))
        let titleBody = try XCTUnwrap(functionBody(prefix: "private var closeButtonTitle", in: source))
        XCTAssertTrue(titleBody.contains("localizer.t(L.Common.close)"))
        XCTAssertTrue(titleBody.contains("localizer.t(L.Dependency.cancelInstallAndClose)"))
        XCTAssertTrue(titleBody.contains("localizer.t(L.Dependency.cancelUpdateAndClose)"))
        XCTAssertTrue(closeButton.contains("installer.cancel()"))
        XCTAssertTrue(closeButton.contains("model.closeDependencySetup()"))
        XCTAssertTrue(closeButton.contains(".help(closeButtonHelpText)"))
        XCTAssertTrue(closeButton.contains(".accessibilityHint(closeButtonHelpText)"))
        XCTAssertTrue(closeButton.contains(".keyboardShortcut(installer.isRunning ? nil : KeyboardShortcut.cancelAction)"),
                      "安装进行中时 Esc 不能顺手把安装终止掉")
        XCTAssertFalse(closeButton.contains("installer.install()"))
        XCTAssertFalse(closeButton.contains("installer.update()"))
        XCTAssertFalse(closeButton.contains("NSWorkspace.shared.open"))
        XCTAssertFalse(closeButton.localizedCaseInsensitiveContains("token"))
        XCTAssertFalse(closeButton.localizedCaseInsensitiveContains("cookie"))

        let helpBody = try XCTUnwrap(functionBody(prefix: "private var closeButtonHelpText", in: source))
        XCTAssertTrue(helpBody.contains("installer.isRunning"))
        XCTAssertTrue(helpBody.contains("localizer.t(L.Dependency.closeRunningHelp)"))
        XCTAssertTrue(helpBody.contains("localizer.t(L.Dependency.closeIdleHelp)"))
        XCTAssertTrue(helpBody.contains("localizer.t(L.Dependency.closeUpdatingHelp)"))
        XCTAssertFalse(helpBody.contains("installer.install()"))
    }

    func testDependencyInstallerExposesSingleComponentUninstallForStorageManagement() throws {
        let source = try dependencySetupSource()
        XCTAssertTrue(source.contains("func uninstall(_ component: DependencySetup.Component)"))
        XCTAssertTrue(source.contains("runBrew(subcommand: \"uninstall\", formulas: [component.formula])"))
        XCTAssertTrue(source.contains("case uninstallIncomplete(Int32)"))
        XCTAssertTrue(source.contains("localizer.t(L.Dependency.uninstallIncomplete"))
        XCTAssertFalse(source.contains("showUninstallConfirm"))
        XCTAssertFalse(source.contains("L.Dependency.deleteDependencies"))
        XCTAssertFalse(source.contains("L.Dependency.uninstallAlertTitle"))
        XCTAssertTrue(source.contains("func install()"))
        XCTAssertTrue(source.contains("subcommand: \"install\""))
    }

    func testDependencyUpdateRunsOnlyFromAClickAndOnlyCountsRealUpgrades() throws {
        let source = try dependencySetupSource()

        let update = try XCTUnwrap(functionBody(prefix: "func update()", in: source))
        XCTAssertTrue(update.contains("guard updatePlan.canUpdate else { return }"))
        XCTAssertTrue(update.contains("runBrew(subcommand: \"upgrade\", formulas: updatePlan.formulas)"))
        XCTAssertFalse(source.contains("/usr/bin/curl"), "绝不 curl | bash")
        XCTAssertFalse(source.contains("\"curl\""), "绝不 curl | bash")

        let refresh = try XCTUnwrap(functionBody(prefix: "func refresh() async", in: source))
        XCTAssertFalse(refresh.contains("runBrew"), "体检只看本机，不运行 Homebrew")
        XCTAssertTrue(refresh.contains("DependencySetup.updatePlan("))

        let after = try XCTUnwrap(functionBody(prefix: "private func refreshAfterBrew", in: source))
        XCTAssertTrue(after.contains("DependencySetup.updateOutcome("), "版本真的变了才算更新成功")
        XCTAssertTrue(after.contains("error = .updateIncomplete(code)"))

        let sheet = try XCTUnwrap(sourceSlice(
            from: "struct DependencySetupSheet: View {",
            to: "private func dependencyErrorText",
            in: source
        ))
        XCTAssertTrue(sheet.contains("model.dependencySetupPurpose == .update"))
        XCTAssertTrue(sheet.contains("if outcome == .updated {"))
        XCTAssertTrue(sheet.contains("model.recordDependencyUpdateSucceeded()"))
        XCTAssertEqual(sheet.components(separatedBy: "model.recordDependencyUpdateSucceeded()").count - 1, 1)
        XCTAssertFalse(sheet.contains(".task { installer.update"), "打开窗口不会自动更新")

        let header = try XCTUnwrap(functionBody(prefix: "private var header", in: sheet))
        XCTAssertTrue(header.contains("L.Dependency.updateTitle"))
        XCTAssertTrue(header.contains("L.Dependency.updateDescription"))

        let manual = try XCTUnwrap(functionBody(prefix: "private func manualUpdateInstruction", in: sheet))
        XCTAssertTrue(manual.contains("L.Dependency.manualUpdateYtDlp"))
        XCTAssertTrue(manual.contains("L.Dependency.manualUpdateDeno"))
    }

    func testDependencySetupSheetExposesAccessibleStatusSemantics() throws {
        let source = try dependencySetupSource()

        let componentRowBody = try XCTUnwrap(functionBody(prefix: "private func componentRow", in: source))
        XCTAssertTrue(componentRowBody.contains("componentStatusIcon(component)"))
        XCTAssertTrue(componentRowBody.contains(".accessibilityElement(children: .combine)"))
        XCTAssertTrue(componentRowBody.contains(".accessibilityLabel(componentAccessibilityLabel(component))"))
        XCTAssertTrue(componentRowBody.contains(".accessibilityValue(componentStatusText(component))"))
        XCTAssertFalse(componentRowBody.contains("localizer.t(L.Dependency.optionalBadge)"))
        XCTAssertFalse(componentRowBody.contains("component.id == \"whisper-cli\""))
        XCTAssertFalse(componentRowBody.contains("installOptional"))

        let helperBody = try XCTUnwrap(
            functionBody(prefix: "private func componentAccessibilityLabel", in: source)
        )
        XCTAssertTrue(helperBody.contains("component.id"))
        XCTAssertTrue(helperBody.contains("componentPurposeText(component)"))
        XCTAssertTrue(helperBody.contains("localizer.t(L.Dependency.componentAccessibilityLabel"))

        let purposeBody = try XCTUnwrap(functionBody(prefix: "private func componentPurposeText", in: source))
        XCTAssertTrue(purposeBody.contains("case \"yt-dlp\": return localizer.t(L.Dependency.purposeYtDlp)"))
        XCTAssertTrue(purposeBody.contains("case \"ffmpeg\": return localizer.t(L.Dependency.purposeFfmpeg)"))
        XCTAssertTrue(purposeBody.contains("case \"deno\": return localizer.t(L.Dependency.purposeDeno)"))
        XCTAssertFalse(purposeBody.contains("purposeWhisperCpp"))

        let logBody = try XCTUnwrap(functionBody(prefix: "private var installLog", in: source))
        XCTAssertTrue(logBody.contains(".accessibilityLabel(localizer.t(L.Dependency.logAccessibility))"))

        let progressBody = try XCTUnwrap(functionBody(prefix: "private var installProgress", in: source))
        XCTAssertTrue(progressBody.contains("localizer.t(L.Dependency.installing)"))
        XCTAssertTrue(progressBody.contains("localizer.t(L.Dependency.updating)"))
        XCTAssertTrue(progressBody.contains(".accessibilityLabel("))
        XCTAssertTrue(progressBody.contains("localizer.t(L.Dependency.installingMissingAccessibility)"))
        XCTAssertTrue(progressBody.contains("localizer.t(L.Dependency.updatingAccessibility)"))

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
