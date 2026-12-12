import XCTest

/// 设置窗口的边界：这里只钉住不能退化的行为（密钥、确认、联网与安装的时机、如实的可用性），
/// 不钉具体排版。设置拆成了 `Sources/Moongate/Settings*.swift` 若干文件，按文件或整体扫描。
final class MacOSSettingsBoundaryTests: XCTestCase {
    // MARK: 草稿保存

    func testDraftSavingDebouncesOrdinaryEditsAndRequiresExplicitCommitForKeys() throws {
        let source = try settingsFile("SettingsView.swift")

        XCTAssertTrue(source.contains("settingsDraftCoordinator = SettingsDraftCoordinator()"))
        XCTAssertTrue(source.contains("recordDraftChange(from: oldValue, to: newValue)"))
        XCTAssertTrue(source.contains("settingsDraftCoordinator.record(draftChangeKind(from: oldValue, to: newValue))"))
        XCTAssertTrue(source.contains("settingsDraftCoordinator.commitImmediately"))
        XCTAssertFalse(source.contains("persistDraftLive"))

        // 四把密钥的任何改动都算敏感改动：必须有明确的提交动作才写入钥匙串。
        let kind = try XCTUnwrap(body(of: "draftChangeKind", in: source))
        for token in ["translationAuthToken", "aiAuthToken", "summaryAuthToken", "cloudASRAuthToken"] {
            XCTAssertTrue(kind.contains("oldValue.\(token) != newValue.\(token)"), token)
        }
        XCTAssertTrue(kind.contains("return .sensitive"))

        // 从 model.settings 同步进草稿不是用户修改，不能触发保存。
        let record = try XCTUnwrap(body(of: "recordDraftChange", in: source))
        XCTAssertTrue(record.contains("guard model.settings != sanitized else { return }"))

        // 打开设置只读取，不保存；关闭窗口才是提交。
        let lifecycle = try XCTUnwrap(body(of: "lifecycleBound", in: source))
        let onAppear = try XCTUnwrap(section(in: lifecycle, from: ".onAppear {", to: ".onChange(of: model.pendingSettingsPaneID)"))
        XCTAssertFalse(onAppear.contains("commitDraftImmediately()"))
        XCTAssertFalse(onAppear.contains("persistDraft"))
        let onDisappear = try XCTUnwrap(section(in: lifecycle, from: ".onDisappear {", to: ".sheet("))
        XCTAssertTrue(onDisappear.contains("commitDraftImmediately()"))
    }

    func testExternalSettingsChangesDoNotOverwriteUnsavedEdits() throws {
        let source = try settingsFile("SettingsView.swift")

        XCTAssertTrue(source.contains(".onChange(of: model.settings)"))
        XCTAssertTrue(source.contains("absorbExternalSettingsChange(from: oldValue, to: newValue)"))
        XCTAssertTrue(source.contains("static func mergingExternalChange("))
        // 切换分区也是离开密钥输入框的一种方式。
        XCTAssertTrue(source.contains("if settingsDraftCoordinator.requiresExplicitCommit"))
    }

    // MARK: 密钥

    func testKeysOnlyLiveInSecureFieldsAndAreNeverShownOrLogged() throws {
        let sources = try allSettingsSources()

        XCTAssertFalse(sources.contains("print("))
        XCTAssertFalse(sources.contains("NSLog("))
        XCTAssertFalse(sources.contains("os_log("))
        XCTAssertFalse(sources.contains("Logger("))

        for line in sources.components(separatedBy: "\n") where line.localizedCaseInsensitiveContains("authToken") {
            XCTAssertFalse(line.contains("Text("), "密钥不得以明文显示：\(line)")
            XCTAssertFalse(line.contains("TextField("), "密钥只能进安全输入框：\(line)")
            XCTAssertFalse(line.contains(".help("), "密钥不得进入提示文字：\(line)")
            XCTAssertFalse(line.contains("settingsNotice"), "密钥不得进入提示条：\(line)")
        }

        let editor = try settingsFile("SettingsComponents.swift")
        XCTAssertTrue(editor.contains("SecureField(localizer.t(L.Settings.apiKey), text: $authToken)"))
        XCTAssertTrue(editor.contains("Button(localizer.t(L.Settings.saveKey)) { saveKey() }"))
        XCTAssertTrue(try XCTUnwrap(body(of: "saveKey", in: editor)).contains("commitDraft()"))

        let subtitles = try settingsFile("SettingsSubtitlesPane.swift")
        XCTAssertTrue(subtitles.contains("SecureField(localizer.t(L.Settings.apiKey), text: $draft.cloudASRAuthToken)"))
    }

    // MARK: 分区

    func testPanesAreGroupedFormsAndDeepLinkIDsStayValid() throws {
        let source = try settingsFile("SettingsView.swift")

        for id in ["general", "downloadOutput", "subtitlesLanguage", "translation", "servicesAccounts", "storage"] {
            XCTAssertTrue(source.contains("\"\(id)\""), "分区 id \(id) 被主窗口用来直达设置，不能改名")
        }
        XCTAssertTrue(source.contains("init?(deepLinkID: String)"))
        XCTAssertTrue(source.contains("SettingsPane(deepLinkID: paneID)"))
        XCTAssertTrue(source.contains("init(model: ViewModel)"))
        XCTAssertTrue(source.contains("self._updater = ObservedObject(wrappedValue: model.updater)"))
        XCTAssertFalse(source.contains("UpdateService()"), "设置复用主程序的更新器，不另建一个")

        let detail = try XCTUnwrap(body(of: "settingsPaneDetail", in: source))
        XCTAssertTrue(detail.contains("Form {"))
        XCTAssertTrue(detail.contains(".formStyle(.grouped)"))
        for pane in ["generalPane", "downloadPane", "subtitlesPane", "translationPane", "accountsPane", "storagePane"] {
            XCTAssertTrue(detail.contains(pane), pane)
        }

        // 每个分区至少有一段说明文字（Section footer），而不是一排没有解释的开关。
        for file in ["SettingsGeneralPane.swift", "SettingsDownloadPane.swift", "SettingsSubtitlesPane.swift",
                     "SettingsTranslationPane.swift", "SettingsAccountsPane.swift", "SettingsStoragePane.swift"] {
            XCTAssertTrue(try settingsFile(file).contains("} footer: {"), file)
        }
    }

    func testSidebarShowsUpdateBadgeWithAccessibleValue() throws {
        let source = try settingsFile("SettingsView.swift")
        let row = try XCTUnwrap(body(of: "settingsPaneRow", in: source))

        XCTAssertTrue(row.contains("pane == .general && updater.updateAvailable"))
        XCTAssertTrue(row.contains(".badge("))
        XCTAssertTrue(row.contains("localizer.t(L.Update.updateAvailableStatus)"))
        XCTAssertTrue(row.contains(".accessibilityValue"))
    }

    // MARK: 下载默认值

    func testDownloadDefaultsUseNewDownloadVocabulary() throws {
        let source = try settingsFile("SettingsDownloadPane.swift")

        XCTAssertTrue(source.contains("DownloadSubtitleOutcome"))
        XCTAssertTrue(source.contains("draft.lastSubtitleMode"))
        // 格式和清晰度与「新建下载」共用同一组选项；存取由 DownloadDefaultsTests 验证。
        XCTAssertTrue(source.contains("$draft.defaultDownloadFormat"))
        XCTAssertTrue(source.contains("$draft.defaultDownloadResolution"))
        XCTAssertTrue(source.contains("ForEach(DownloadFormatChoice.allCases)"))
        XCTAssertTrue(source.contains("ForEach(DownloadResolution.allCases)"))
        XCTAssertTrue(source.contains("$draft.translationTargetLanguage"))
        XCTAssertTrue(source.contains("L.Settings.defaultSubtitles"))
        XCTAssertTrue(source.contains("L.Settings.saveLocation"))
        // 保存位置只显示名字，不显示完整路径。
        XCTAssertFalse(source.contains("Text(ViewModel.appDownloadsDirectory.path"))
    }

    // MARK: 翻译

    func testTranslationOffersOneServiceChoiceAndOnlyWhatWorksOnThisMac() throws {
        let source = try settingsFile("SettingsTranslationPane.swift")

        XCTAssertTrue(source.contains("Picker(localizer.t(L.Settings.translationService)"))
        XCTAssertTrue(source.contains("ForEach(offeredTranslationProviders)"))

        // 可选项只有三种；Apple PCC / Cloud Pro 这类在这台 Mac 上永远就绪不了的引擎不在其中。
        let provider = try XCTUnwrap(section(in: source, from: "enum SettingsTranslationProvider", to: "var id: String"))
        XCTAssertTrue(provider.contains("case apple"))
        XCTAssertTrue(provider.contains("case anthropic"))
        XCTAssertTrue(provider.contains("case openAI"))
        XCTAssertFalse(provider.localizedCaseInsensitiveContains("pcc"))
        XCTAssertFalse(provider.localizedCaseInsensitiveContains("cloudPro"))

        let offered = try XCTUnwrap(body(of: "offeredTranslationProviders", in: source))
        XCTAssertTrue(offered.contains("Self.systemTranslationIsAvailable"))
        XCTAssertTrue(try XCTUnwrap(body(of: "systemTranslationIsAvailable", in: source)).contains("#available(macOS 26.0, *)"))

        // 选系统翻译只写入系统翻译引擎，从不写入 PCC / Cloud Pro。
        let select = try XCTUnwrap(body(of: "selectTranslationProvider", in: source))
        XCTAssertTrue(select.contains("Self.preferredSystemTranslationEngine"))
        XCTAssertTrue(source.contains("preferredSystemTranslationEngine: TranslationEngine = .appleTranslationLowLatency"))
        XCTAssertFalse(select.contains("appleFoundation"))

        // 系统翻译的就绪状态来自真实检测，不是写死的「可用」。
        let refresh = try XCTUnwrap(body(of: "refreshDraftRuntimeReadiness", in: source))
        XCTAssertTrue(refresh.contains("translationRuntimeReadiness("))
        XCTAssertTrue(refresh.contains("AppleRuntimeReadinessEvaluator()"))
        XCTAssertTrue(try XCTUnwrap(body(of: "translationReadinessContext", in: source))
            .contains("draft.preferredSourceLanguage"))
    }

    func testSeparateServicesStayReachableBehindAdvancedAndKeepSavedValues() throws {
        let source = try settingsFile("SettingsTranslationPane.swift")

        XCTAssertTrue(source.contains("L.Settings.showAdvancedTranslation"))
        let pane = try XCTUnwrap(body(of: "translationPane", in: source))
        let advanced = try XCTUnwrap(section(in: pane, from: "if translationAdvancedExpanded", to: "\n    }"))
        XCTAssertTrue(advanced.contains("separateTranslationServiceSection"))
        XCTAssertTrue(advanced.contains("summaryServiceSection"))

        // 三组已保存的服务字段都还接在界面上。
        for field in ["$draft.aiBaseURL", "$draft.aiModel", "$draft.aiAuthToken",
                      "$draft.translationBaseURL", "$draft.translationModel", "$draft.translationAuthToken",
                      "$draft.summaryBaseURL", "$draft.summaryModel", "$draft.summaryAuthToken"] {
            XCTAssertTrue(source.contains(field), field)
        }
        XCTAssertTrue(source.contains("draft.translationFollowsDefault"))
        XCTAssertTrue(source.contains("draft.summaryFollowsDefault"))
        XCTAssertTrue(source.contains("commitDraft: commitDraftImmediately"))

        // 切到系统翻译不清空已填的服务地址、模型和密钥。
        let select = try XCTUnwrap(body(of: "selectTranslationProvider", in: source))
        for field in ["BaseURL = \"\"", "Model = \"\"", "AuthToken = \"\""] {
            XCTAssertFalse(select.contains(field), field)
        }
    }

    func testNetworkRequestsOnlyHappenFromTheCheckConnectionButton() throws {
        let editor = try settingsFile("SettingsComponents.swift")
        let check = try XCTUnwrap(body(of: "checkConnection", in: editor))

        XCTAssertTrue(check.contains("guard commitDraft() else { return }"))
        XCTAssertTrue(check.contains("listTranslationModels(settings: settings)"))
        XCTAssertTrue(check.contains("testTranslationConnection(settings: settings)"))
        XCTAssertTrue(editor.contains("Button(localizer.t(L.Settings.checkConnection))"))

        let sources = try allSettingsSources()
        XCTAssertEqual(sources.components(separatedBy: "listTranslationModels(").count - 1, 1)
        XCTAssertEqual(sources.components(separatedBy: "testTranslationConnection(").count - 1, 1)
        XCTAssertEqual(editor.components(separatedBy: "checkConnection()").count - 1, 2,
                       "检查连接只由按钮触发：一次定义、一次调用")
        XCTAssertFalse(sources.contains("URLSession"))

        // 模型：先有合理的输入框，检查连接后变成列表，并保留「其他…」出口。
        XCTAssertTrue(editor.contains("L.Settings.modelOther"))
        XCTAssertTrue(editor.contains("L.Settings.modelCustomName"))
    }

    // MARK: 云端识别

    func testCloudRecognitionFieldsOnlyAppearAfterEnableAndConsent() throws {
        let source = try settingsFile("SettingsSubtitlesPane.swift")
        let sectionBody = try XCTUnwrap(body(of: "cloudRecognitionServiceSection", in: source))

        let enable = try XCTUnwrap(sectionBody.range(of: "$draft.cloudASREnabled"))
        let enabledGate = try XCTUnwrap(sectionBody.range(of: "if draft.cloudASREnabled {"))
        let consent = try XCTUnwrap(sectionBody.range(of: "$draft.cloudASRConsentAccepted"))
        let consentGate = try XCTUnwrap(sectionBody.range(of: "if draft.cloudASRConsentAccepted {"))
        let fields = try XCTUnwrap(sectionBody.range(of: "cloudRecognitionServiceFields"))
        XCTAssertTrue(enable.lowerBound < enabledGate.lowerBound)
        XCTAssertTrue(enabledGate.lowerBound < consent.lowerBound)
        XCTAssertTrue(consent.lowerBound < consentGate.lowerBound)
        XCTAssertTrue(consentGate.lowerBound < fields.lowerBound)

        // 服务地址、模型和密钥只在那一个受同意保护的分组里。
        XCTAssertEqual(source.components(separatedBy: "cloudRecognitionServiceFields").count - 1, 2)
        let fieldBody = try XCTUnwrap(body(of: "cloudRecognitionServiceFields", in: source))
        for field in ["$draft.cloudASRBaseURL", "$draft.cloudASRModel", "$draft.cloudASRAuthToken"] {
            XCTAssertTrue(fieldBody.contains(field), field)
            XCTAssertEqual(source.components(separatedBy: field).count - 1, 1, field)
        }
        // 设置界面不会替用户打开云端识别或代为同意。
        let sources = try allSettingsSources()
        XCTAssertFalse(sources.contains("cloudASREnabled = true"))
        XCTAssertFalse(sources.contains("cloudASRConsentAccepted = true"))
    }

    // MARK: 账号

    func testAccountsShowPerSiteStatusWithoutExposingCookies() throws {
        let source = try settingsFile("SettingsAccountsPane.swift")

        XCTAssertTrue(source.contains("ForEach(CookieSites.all, id: \\.key)"))
        XCTAssertTrue(source.contains("CookieSites.savedLoginVerdict(site, records: records)"))
        XCTAssertTrue(source.contains("AppSettings.siteCookieFileURL(site.key)"))
        XCTAssertTrue(source.contains("L.Settings.loginStatusSignedIn"))
        XCTAssertTrue(source.contains("L.Settings.loginStatusSignedOut"))
        XCTAssertTrue(source.contains("LoginSheet("))
        XCTAssertTrue(source.contains("model.queue.retryFailedNeedingLogin(site: request.site)"))

        // 只用判定结果：cookie 的名字和取值不进入界面、提示或日志。
        XCTAssertFalse(source.contains(".value"))
        XCTAssertFalse(source.contains("record.name"))
        XCTAssertFalse(source.contains("cookie.name"))
        XCTAssertFalse(source.contains("print("))
    }

    func testSigningOutAndClearingLoginsAreConfirmed() throws {
        let source = try settingsFile("SettingsAccountsPane.swift")

        XCTAssertEqual(source.components(separatedBy: ".confirmationDialog(").count - 1, 2)
        try assertOnlyCalledFromConfirmation("signOutPendingSite", in: source)
        try assertOnlyCalledFromConfirmation("clearAllLogins", in: source)
        XCTAssertTrue(source.contains("Text(localizer.t(L.Settings.clearLoginHelp))"))
        XCTAssertTrue(source.contains("Text(localizer.t(L.Settings.signOutDialogMessage))"))

        // 退出一个站点只清它自己的登录文件。
        let signOut = try XCTUnwrap(body(of: "signOutPendingSite", in: source))
        XCTAssertTrue(signOut.contains("NetscapeCookieFile.clear(at: AppSettings.siteCookieFileURL(site.key))"))
        XCTAssertTrue(signOut.contains("CookieSites.domainAllowed(site, cookie.domain)"))
        XCTAssertFalse(signOut.contains("removeData("))
    }

    // MARK: 组件与存储

    func testComponentStatusIsLocalAndInstallNeedsAnExplicitClick() throws {
        let source = try settingsFile("SettingsStoragePane.swift")

        // One check answers both ffmpeg questions: the pane refreshes the shared service, whose
        // burn-capable lookup is DependencySetup.check() (the burner's own口径).
        let refresh = try XCTUnwrap(body(of: "refreshComponentStatus", in: source))
        XCTAssertTrue(refresh.contains("model.components.refreshStatuses()"))
        XCTAssertTrue(refresh.contains("model.components.refreshFFmpeg()"))
        let service = try settingsFile("Components/ComponentService.swift")
        let standard = try XCTUnwrap(body(of: "standard", in: service))
        XCTAssertTrue(standard.contains("DependencySetup.check()"))
        XCTAssertFalse(source.contains("componentStatus =="), "No second, separate ffmpeg check in the pane")
        let open = try XCTUnwrap(body(of: "openComponentSetup", in: source))
        XCTAssertTrue(open.contains("model.requestDependencySetup()"))
        XCTAssertEqual(source.components(separatedBy: "openComponentSetup()").count - 1, 2,
                       "组件面板只由按钮打开：一次定义、一次调用")

        // 设置本身不安装、不更新、不下载任何组件。
        let sources = try allSettingsSources()
        for forbidden in ["DependencySetup.install", "DependencyInstaller", "brew install", "Process()",
                          "refreshDependencies()", "installMissing"] {
            XCTAssertFalse(sources.contains(forbidden), forbidden)
        }
        XCTAssertFalse(sources.contains("SPUStandardUpdaterController"), "更新只经由共享的 Sparkle 更新器")
    }

    func testStorageRemovalIsConfirmedAndNeverTouchesDownloads() throws {
        let source = try settingsFile("SettingsStoragePane.swift")

        XCTAssertEqual(source.components(separatedBy: ".confirmationDialog(").count - 1, 2)
        try assertOnlyCalledFromConfirmation("deleteAllLocalRecognitionAssets", in: source)
        try assertOnlyCalledFromConfirmation("clearRecognitionCache", in: source)

        // 已下载的视频在这里只显示大小；删除只在资料库里逐个进行，才知道有没有任务在用。
        XCTAssertFalse(source.contains("trashItem"))
        XCTAssertTrue(source.contains("ViewModel.appDownloadsDirectory"))
        XCTAssertTrue(source.contains("size: storageSizes[\"downloads\"],\n                actionTitle: nil,"))
        XCTAssertFalse(source.contains(".downloadsDirectory, in: .userDomainMask"))

        // 失败提示可照做，不带内部路径或系统原始错误。
        XCTAssertFalse(source.contains("error.localizedDescription"))
        XCTAssertFalse(source.contains("Text(supportDataURL.path"))
    }

    // MARK: 更新

    func testUpdateSectionExposesSparkleCheckAndReleaseFallback() throws {
        let source = try settingsFile("SettingsGeneralPane.swift")
        let section = try XCTUnwrap(body(of: "updateSection", in: source))

        XCTAssertTrue(section.contains("updater.currentVersion"))
        XCTAssertTrue(section.contains("L.Update.currentVersion"))
        XCTAssertTrue(section.contains("startUpdateCheckFromSettings()"))
        XCTAssertTrue(section.contains(".disabled(!updater.canCheckForUpdates)"))
        XCTAssertTrue(section.contains("updater.openReleasesPage()"))
        XCTAssertTrue(section.contains("updater.taskBlock.visibleCount"),
                      "被任务挡住时的提示按当前任务数显示，不是点击那一刻的文字")
        XCTAssertTrue(source.contains("L.Update.check"))
        XCTAssertTrue(source.contains("L.Update.openReleases"))
        // 下载和安装完全交给 Sparkle；设置里没有自制的下载/安装流程。
        XCTAssertFalse(source.contains("downloadAndInstall"))
        XCTAssertFalse(source.contains("case .downloading"))
        XCTAssertFalse(source.contains("case .installerOpened"))

        let helper = try XCTUnwrap(body(of: "startUpdateCheckFromSettings", in: source))
        XCTAssertTrue(helper.contains("model.queue.openTaskCount"))
        XCTAssertTrue(helper.contains("guard !updater.blockInstallDueToOpenTasks"))
        XCTAssertTrue(helper.contains("updater.checkForUpdates()"))
        XCTAssertEqual(source.components(separatedBy: "updater.checkForUpdates()").count - 1, 1,
                       "检查更新只由按钮触发")
    }

    func testUpdateServiceWrapsSparkleNativeUpdater() throws {
        let source = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Moongate")
            .appendingPathComponent("UpdateService.swift"))

        XCTAssertTrue(source.contains("SPUStandardUpdaterController"))
        XCTAssertTrue(source.contains("SPUStandardUserDriverDelegate"))
        XCTAssertTrue(source.contains("userDriverDelegate: self"))
        XCTAssertTrue(source.contains("prepareForUpdateUI?()"))
        XCTAssertTrue(source.contains("@Published private(set) var canCheckForUpdates"))
        XCTAssertTrue(source.contains("updaterController.checkForUpdates(nil)"))
        // UPDATE-MAC-001：移除 no-op 的 silent 检查，后台检查交给 Sparkle 调度。
        XCTAssertFalse(source.contains("guard !silent else { return }"))
        XCTAssertTrue(source.contains("NSWorkspace.shared.open(releasesPageURL)"))
        XCTAssertFalse(source.contains("hasAvailableUpdate"))
        // 红点来自 Sparkle 的更新回调，不来自「将要弹出对话框」。
        XCTAssertTrue(source.contains("updaterDelegate: self"))
        let modalAlert = try XCTUnwrap(body(of: "standardUserDriverWillShowModalAlert", in: source))
        XCTAssertFalse(modalAlert.contains("badge"))
    }

    // MARK: - 工具

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func settingsDirectory() -> URL {
        packageRoot().appendingPathComponent("Sources").appendingPathComponent("Moongate")
    }

    private func settingsFile(_ name: String) throws -> String {
        try String(contentsOf: settingsDirectory().appendingPathComponent(name))
    }

    /// 设置窗口的全部界面源码（`Settings*.swift`，不含只做保存调度的 SettingsDraftCoordinator）。
    private func allSettingsSources() throws -> String {
        let names = try FileManager.default.contentsOfDirectory(atPath: settingsDirectory().path)
            .filter { $0.hasPrefix("Settings") && $0.hasSuffix(".swift") && $0 != "SettingsDraftCoordinator.swift" }
            .sorted()
        XCTAssertTrue(names.contains("SettingsView.swift"))
        return try names.map { try settingsFile($0) }.joined(separator: "\n")
    }

    /// 破坏性动作只能出现两次：一次定义，一次在确认对话框的破坏性按钮里。
    private func assertOnlyCalledFromConfirmation(
        _ name: String,
        in source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let parts = source.components(separatedBy: "\(name)()")
        XCTAssertEqual(parts.count - 1, 2, "\(name) 只能由确认对话框调用", file: file, line: line)
        guard parts.count == 3 else { return }
        let beforeCall = parts[0].contains("func \(name)") ? parts[1] : parts[0]
        let lines = beforeCall.components(separatedBy: "\n")
        let nearby = lines.suffix(8).joined(separator: "\n")
        XCTAssertTrue(nearby.contains(".confirmationDialog("), "\(name) 之前必须先确认", file: file, line: line)
        XCTAssertTrue(nearby.contains("role: .destructive"), "\(name) 的确认按钮要标为破坏性", file: file, line: line)
    }

    private func body(of name: String, in source: String) -> String? {
        let declarations = ["func \(name)(", "func \(name)<", "var \(name):"]
        guard let declaration = declarations.compactMap({ source.range(of: $0) }).first,
              let openingBrace = source[declaration.lowerBound...].firstIndex(of: "{") else {
            return nil
        }
        var depth = 0
        var cursor = openingBrace
        while cursor < source.endIndex {
            switch source[cursor] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    return String(source[openingBrace...cursor])
                }
            default: break
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    private func section(in source: String, from: String, to: String) -> String? {
        guard let start = source.range(of: from) else { return nil }
        guard let end = source.range(of: to, range: start.upperBound..<source.endIndex) else {
            return String(source[start.lowerBound...])
        }
        return String(source[start.lowerBound..<end.lowerBound])
    }
}
