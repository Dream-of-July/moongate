import XCTest
import MoongateCore
@testable import Moongate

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
        XCTAssertTrue(record.contains("guard model.settings != sanitized else {"))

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

        // The cloud recognition section moved to the Recognition page with its key field.
        let recognition = try settingsFile("SettingsRecognitionPane.swift")
        XCTAssertTrue(recognition.contains("SecureField(localizer.t(L.Settings.apiKey), text: $draft.cloudASRAuthToken)"))
    }

    // MARK: 分区

    /// Five pages: About is gone. Its version and Check for Updates are at the end of
    /// General, the build marker is in the system About panel, and release notes, GitHub
    /// and Export Diagnostics are in the Help menu.
    func testFivePagesAreGroupedFormsAndEveryOldDeepLinkStillLands() throws {
        XCTAssertEqual(SettingsPane.allCases, [.general, .subtitlesTranslation, .recognition, .servicesAccounts, .storage])

        // 主窗口、旧版本和队列恢复动作用这些标识直达设置：每一个都要落到对应的那一页。
        let expected: [String: SettingsPane] = [
            "general": .general, "videoOutput": .general, "downloadOutput": .general,
            "subtitles": .subtitlesTranslation, "localSpeech": .subtitlesTranslation,
            "subtitlesLanguage": .subtitlesTranslation, "aiServices": .subtitlesTranslation,
            "translation": .subtitlesTranslation, "subtitlesTranslation": .subtitlesTranslation,
            "recognition": .recognition, "recognitionModels": .recognition,
            "siteLogin": .servicesAccounts, "servicesAccounts": .servicesAccounts,
            "components": .storage, "storage": .storage,
            "updates": .general, "about": .general,
        ]
        for (id, pane) in expected {
            XCTAssertEqual(SettingsPane(deepLinkID: id), pane, id)
        }
        for pane in SettingsPane.allCases {
            XCTAssertEqual(SettingsPane(deepLinkID: pane.rawValue), pane, pane.rawValue)
        }
        XCTAssertNil(SettingsPane(deepLinkID: "performance"))

        let source = try settingsFile("SettingsView.swift")
        XCTAssertTrue(source.contains("SettingsPane(deepLinkID: paneID)"))
        XCTAssertTrue(source.contains("init(model: ViewModel)"))
        XCTAssertTrue(source.contains("self._updater = ObservedObject(wrappedValue: model.updater)"))
        XCTAssertFalse(source.contains("UpdateService()"), "设置复用主程序的更新器，不另建一个")

        // 五个标签页，每页一张系统分组表单。
        let root = try XCTUnwrap(body(of: "settingsRoot", in: source))
        XCTAssertTrue(root.contains("TabView(selection: paneSelection)"))
        XCTAssertTrue(root.contains("ForEach(SettingsPane.allCases)"))
        let form = try XCTUnwrap(body(of: "settingsPaneForm", in: source))
        XCTAssertTrue(form.contains("Form {"))
        XCTAssertTrue(form.contains(".formStyle(.grouped)"))
        for pane in ["generalPane", "subtitlesPane", "translationPane", "advancedSection", "recognitionModelsPane",
                     "accountsPane", "storagePane"] {
            XCTAssertTrue(form.contains(pane), pane)
        }
        // Subtitles & Translation in the order the work happens: translation, where subtitles
        // come from, how they look, then Advanced last.
        let order = ["translationPane", "subtitlesPane", "advancedSection"].compactMap { form.range(of: $0)?.lowerBound }
        XCTAssertEqual(order.count, 3)
        XCTAssertEqual(order, order.sorted())
        XCTAssertFalse(form.contains("aboutPane"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: packageRoot().appendingPathComponent("Sources/Moongate/SettingsAboutPane.swift").path
        ))

        // Spec 2.24: a footer only where the section needs a sentence. A control's own
        // explanation is its subtitle line (a second Text in the label), and a footer that was
        // not true ("新下载" said fields were filled in) is gone.
        for file in ["SettingsSubtitlesPane.swift", "SettingsTranslationPane.swift", "SettingsRecognitionPane.swift",
                     "SettingsAccountsPane.swift", "SettingsStoragePane.swift"] {
            XCTAssertTrue(try settingsFile(file).contains("} footer: {"), file)
        }
        for file in ["SettingsGeneralPane.swift", "SettingsDownloadPane.swift"] {
            XCTAssertFalse(try settingsFile(file).contains("} footer: {"), file)
        }
        let general = try settingsFile("SettingsGeneralPane.swift")
        XCTAssertTrue(general.contains("Text(localizer.t(L.Settings.appLanguageFooter))"), "the language picker's subtitle")
        XCTAssertFalse(try settingsFile("SettingsDownloadPane.swift").contains("L.Settings.downloadDefaultsFooter"))
    }

    func testGeneralTabShowsUpdateBadgeWithAccessibleValueAndBlockedUpdatesLandThere() throws {
        let source = try settingsFile("SettingsView.swift")
        let root = try XCTUnwrap(body(of: "settingsRoot", in: source))
        XCTAssertTrue(root.contains(".badge(pane == .general && updater.updateAvailable ? 1 : 0)"))
        let label = try XCTUnwrap(body(of: "settingsPaneLabel", in: source))
        XCTAssertTrue(label.contains("pane == .general && updater.updateAvailable"))
        XCTAssertTrue(label.contains("localizer.t(L.Update.updateAvailableStatus)"))
        XCTAssertTrue(label.contains(".accessibilityValue"))

        // 被未完成的任务挡住的更新检查，打开的是「通用」页（更新区在它末尾）。
        let app = try settingsFile("App.swift")
        let workspace = try settingsFile("LibraryWorkspaceModel.swift")
        for text in [app, workspace] {
            XCTAssertTrue(text.contains("openSettings(paneID: SettingsPane.general.rawValue)"))
            XCTAssertFalse(text.contains("SettingsPane.about"))
        }
    }

    // MARK: 下载默认值

    func testDownloadDefaultsUseNewDownloadVocabulary() throws {
        let source = try settingsFile("SettingsDownloadPane.swift")

        XCTAssertTrue(source.contains("DownloadSubtitleOutcome"))
        // The 默认字幕 picker is gone; its key is kept and still merged (resuming old tasks uses it).
        XCTAssertTrue(try settingsFile("SettingsDraftCoordinator.swift").contains("retainDraftEdit(\\.lastSubtitleMode)"))
        // 格式和清晰度与「新建下载」共用同一组选项；存取由 DownloadDefaultsTests 验证。
        XCTAssertTrue(source.contains("$draft.defaultDownloadFormat"))
        XCTAssertTrue(source.contains("$draft.defaultDownloadResolution"))
        XCTAssertTrue(source.contains("ForEach(DownloadFormatChoice.allCases)"))
        XCTAssertTrue(source.contains("ForEach(DownloadResolution.allCases)"))
        // Spec 2.24: the add popover overwrote 默认字幕 every time, so the picker is gone (the
        // key stays: resuming old tasks falls back on it). The target language is set once,
        // on the Subtitles & Translation page.
        let defaults = try XCTUnwrap(body(of: "downloadDefaultsSection", in: source))
        XCTAssertFalse(defaults.contains("L.Settings.defaultSubtitles"))
        XCTAssertFalse(defaults.contains("targetLanguagePicker"))
        XCTAssertTrue(defaults.contains("L.Settings.downloadDefaultsSection"))
        XCTAssertTrue(try XCTUnwrap(body(of: "translationServiceSection", in: try settingsFile("SettingsTranslationPane.swift")))
            .contains("targetLanguagePicker"))
        XCTAssertTrue(source.contains("$draft.translationTargetLanguage"))
        // 新下载的默认值在「通用」页。
        XCTAssertTrue(try XCTUnwrap(body(of: "generalPane", in: try settingsFile("SettingsGeneralPane.swift")))
            .contains("downloadDefaultsSection"))
        // 并发、编码方式、1080p 和 H.264 不再单独列出（由自动值代替，见 SettingsMergeTests）。
        let sources = try allSettingsSources()
        for removed in ["$draft.maxConcurrentDownloads", "$draft.maxConcurrentBurns", "$draft.encodeBackend",
                        "$draft.burnAlwaysH264", "draft.maxBurnHeight", "$draft.completionSoundEnabled",
                        "$draft.completionNotificationsEnabled", "$draft.cloudASRConsentAccepted"] {
            XCTAssertFalse(sources.contains(removed), removed)
        }
    }

    // MARK: 翻译

    func testTranslationOffersOneServiceChoiceAndOnlyWhatWorksOnThisMac() throws {
        let source = try settingsFile("SettingsTranslationPane.swift")

        XCTAssertTrue(source.contains("Picker(selection: translationProviderBinding)"))
        XCTAssertTrue(source.contains("Label(localizer.t(L.Settings.translationService)"))
        XCTAssertTrue(source.contains("ForEach(offeredTranslationProviders)"))

        // 本机三种（自动、系统翻译、Apple Intelligence）加两种 API；Apple PCC / Cloud Pro 这类在这台 Mac 上永远就绪不了的引擎不在其中。
        let provider = try XCTUnwrap(section(in: source, from: "enum SettingsTranslationProvider", to: "var id: String"))
        XCTAssertTrue(provider.contains("case automatic\n"))
        XCTAssertTrue(provider.contains("case apple\n"))
        XCTAssertTrue(provider.contains("case appleIntelligence\n"))
        XCTAssertTrue(provider.contains("case anthropic"))
        XCTAssertTrue(provider.contains("case openAI"))
        XCTAssertFalse(provider.localizedCaseInsensitiveContains("pcc"))
        XCTAssertFalse(provider.localizedCaseInsensitiveContains("cloudPro"))

        // 总是全部列出，能不能用由状态行说明。
        XCTAssertEqual(SettingsTranslationProvider.offered, [.automatic, .apple, .appleIntelligence, .anthropic, .openAI])

        // 选本机翻译只写入系统翻译引擎和本机路线，从不写入 PCC / Cloud Pro，也不动已填的 API 服务。
        for provider in [SettingsTranslationProvider.automatic, .apple, .appleIntelligence] {
            var settings = AppSettings()
            settings.aiEngine = .openAICompatible
            settings.aiBaseURL = "https://api.example/v1"
            settings.aiModel = "m"
            settings.aiAuthToken = "test"
            let before = LLMEndpointConfig(engine: settings.aiEngine, baseURL: settings.aiBaseURL,
                                           model: settings.aiModel, authToken: settings.aiAuthToken)
            let preference = try XCTUnwrap(provider.localPreference)
            XCTAssertTrue(settings.selectSubtitleTranslation(preference))
            XCTAssertEqual(settings.effectiveTranslationConfig.engine, .appleTranslationLowLatency)
            XCTAssertEqual(SettingsTranslationProvider(localPreference: settings.subtitleTranslationPreference), provider)
            XCTAssertEqual(LLMEndpointConfig(engine: settings.aiEngine, baseURL: settings.aiBaseURL,
                                             model: settings.aiModel, authToken: settings.aiAuthToken), before)
        }
        let select = try XCTUnwrap(body(of: "selectTranslationProvider", in: source))
        XCTAssertTrue(select.contains("draft.selectSubtitleTranslation(preference)"))
        XCTAssertTrue(select.contains("draft.localSubtitleSelection = nil"), "换成 API 服务后不留本机路线")
        XCTAssertFalse(select.contains("appleFoundation"))

        // 系统翻译的就绪状态来自真实检测，不是写死的「可用」。
        let refresh = try XCTUnwrap(body(of: "refreshDraftRuntimeReadiness", in: source))
        XCTAssertTrue(refresh.contains("translationRuntimeReadiness("))
        XCTAssertTrue(refresh.contains("AppleRuntimeReadinessEvaluator()"))
        XCTAssertTrue(try XCTUnwrap(body(of: "translationReadinessContext", in: source))
            .contains("draft.preferredSourceLanguage"))
    }

    func testOneServiceEditorAndSeparateServicesCanOnlyBeTurnedBackToTheMainOne() throws {
        let source = try settingsFile("SettingsTranslationPane.swift")

        // 没有「显示高级选项」：原声语言和翻译规划直接在页面上。
        XCTAssertFalse(source.contains("L.Settings.showAdvancedTranslation"))
        XCTAssertFalse(source.contains("translationAdvancedExpanded"))
        let pane = try XCTUnwrap(body(of: "translationPane", in: source))
        XCTAssertTrue(pane.contains("translationServiceSection"))
        // Source language and planning are in the one Advanced section at the end of the page.
        let advanced = try XCTUnwrap(body(of: "advancedSection", in: source))
        XCTAssertTrue(advanced.contains("translationBehaviorSection"))
        XCTAssertTrue(advanced.contains("screenTextJudgementPicker"))
        XCTAssertTrue(advanced.contains("separateServicesSection"))
        XCTAssertTrue(advanced.contains("L.Settings.advancedSection"))

        // 平时编辑的那组服务字段还接在界面上。
        for field in ["$draft.aiBaseURL", "$draft.aiModel", "$draft.aiAuthToken",
                      "$draft.translationBaseURL", "$draft.translationModel", "$draft.translationAuthToken"] {
            XCTAssertTrue(source.contains(field), field)
        }
        XCTAssertTrue(source.contains("commitDraft: commitDraftImmediately"))

        // 以前另配的服务照常生效，界面只能把它改回跟随主服务；已填的内容一个字都不动。
        let separate = try XCTUnwrap(body(of: "separateServicesSection", in: source))
        XCTAssertTrue(separate.contains("draft.translationFollowsDefault = true"))
        XCTAssertTrue(separate.contains("draft.summaryFollowsDefault = true"))
        XCTAssertTrue(separate.contains("L.Settings.useMainService"))
        for field in ["summaryBaseURL", "summaryModel", "summaryAuthToken", "summaryEngine"] {
            XCTAssertFalse(source.contains("draft.\(field) ="), field)
            XCTAssertFalse(source.contains("$draft.\(field)"), field)
        }
        // 另配的翻译规划服务只在翻译规划开着时才提（关着时它什么都不影响）。
        XCTAssertTrue(try XCTUnwrap(body(of: "showsSeparateSummaryNotice", in: source))
            .contains("draft.smartTranslationPromptsEnabled"))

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

    func testCloudRecognitionTurnsOnOnlyThroughItsConfirmation() throws {
        // Moved with its section to the Recognition page (spec 2.26).
        let source = try settingsFile("SettingsRecognitionPane.swift")
        XCTAssertTrue(try XCTUnwrap(body(of: "recognitionModelsPane", in: source)).contains("cloudRecognitionServiceSection"))
        XCTAssertFalse(try settingsFile("SettingsSubtitlesPane.swift").contains("cloudRecognitionServiceSection"))
        let sectionBody = try XCTUnwrap(body(of: "cloudRecognitionServiceSection", in: source))

        // 一个开关；打开先弹确认框，确认按钮才写入（两项一起写见 SettingsMergeTests）。
        let toggle = try XCTUnwrap(sectionBody.range(of: "isOn: cloudRecognitionBinding"))
        let dialog = try XCTUnwrap(sectionBody.range(of: ".confirmationDialog("))
        let confirm = try XCTUnwrap(sectionBody.range(of: "draft.setCloudRecognitionEnabled(true)"))
        let gate = try XCTUnwrap(sectionBody.range(of: "if draft.cloudRecognitionEnabled {"))
        let fields = try XCTUnwrap(sectionBody.range(of: "cloudRecognitionServiceFields"))
        XCTAssertTrue(toggle.lowerBound < dialog.lowerBound)
        XCTAssertTrue(dialog.lowerBound < confirm.lowerBound)
        XCTAssertTrue(confirm.lowerBound < gate.lowerBound)
        XCTAssertTrue(gate.lowerBound < fields.lowerBound)
        XCTAssertTrue(sectionBody.contains("L.Settings.cloudASRConfirmMessage"))
        let binding = try XCTUnwrap(body(of: "cloudRecognitionBinding", in: source))
        XCTAssertTrue(binding.contains("showCloudRecognitionConfirm = true"))
        XCTAssertTrue(binding.contains("draft.setCloudRecognitionEnabled(false)"))
        XCTAssertFalse(binding.contains("setCloudRecognitionEnabled(true)"))

        // 服务地址、模型和密钥只在那一个受同意保护的分组里。
        XCTAssertEqual(source.components(separatedBy: "cloudRecognitionServiceFields").count - 1, 2)
        let fieldBody = try XCTUnwrap(body(of: "cloudRecognitionServiceFields", in: source))
        for field in ["$draft.cloudASRBaseURL", "$draft.cloudASRModel", "$draft.cloudASRAuthToken"] {
            XCTAssertTrue(fieldBody.contains(field), field)
            XCTAssertEqual(source.components(separatedBy: field).count - 1, 1, field)
        }
        // 只有确认按钮能打开它；设置界面别处不会替用户打开或代为同意。
        let sources = try allSettingsSources()
        XCTAssertEqual(sources.components(separatedBy: "setCloudRecognitionEnabled(true)").count - 1, 1)
        XCTAssertFalse(sources.contains("cloudASREnabled = true"))
        XCTAssertFalse(sources.contains("cloudASRConsentAccepted = true"))
    }

    // MARK: 账号

    func testAccountsShowPerSiteStatusWithoutExposingCookies() throws {
        let source = try settingsFile("SettingsAccountsPane.swift")

        XCTAssertTrue(source.contains("ForEach(accountSites, id: \\.key)"))
        XCTAssertTrue(source.contains("CookieSites.accountSites(savedKeys: savedSiteKeys)"))
        let refreshStart = try XCTUnwrap(source.range(of: "func refreshLoginStatus() {"))
        let refreshEnd = try XCTUnwrap(source.range(of: "\n    }", range: refreshStart.upperBound..<source.endIndex))
        let refresh = source[refreshStart.upperBound..<refreshEnd.lowerBound]
        XCTAssertTrue(refresh.contains("states[site.key] = CookieSites.accountStatus(site, reading: {\n                try NetscapeCookieFile.readExisting(from: AppSettings.siteCookieFileURL(site.key))\n            })"),
                      "A per-site read error must reach the status decision, not collapse into absent cookies")
        XCTAssertTrue(refresh.contains("siteLoginStates = states"))
        let rowStart = try XCTUnwrap(source.range(of: "private func siteLoginRow(_ site: CookieSite) -> some View {"))
        let rowEnd = try XCTUnwrap(source.range(of: "\n    }", range: rowStart.upperBound..<source.endIndex))
        let row = source[rowStart.upperBound..<rowEnd.lowerBound]
        XCTAssertTrue(row.contains("let status = siteLoginStates[site.key] ?? .signedOut"))
        XCTAssertTrue(row.contains("Text(statusText(status))"), "The view records no raw account data")
        XCTAssertTrue(source.contains("L.Settings.loginExpired"))
        XCTAssertTrue(source.contains("L.Settings.loginUncertain"))
        XCTAssertTrue(source.contains("CookieSites.loginURL(otherLoginAddress)"))
        XCTAssertTrue(source.contains("startURL: request.startURL"))
        XCTAssertTrue(source.contains("if savedSiteKeys.contains(site.key)"))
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
        // 「清除所有登录…」 only when there is a login to clear; its explanation is in the dialog.
        let pane = try XCTUnwrap(body(of: "accountsPane", in: source))
        XCTAssertTrue(pane.contains("if hasAnySavedLogin {"))
        XCTAssertFalse(pane.contains("L.Settings.loginSection"), "the page name already says it")
        XCTAssertFalse(pane.contains("Text(localizer.t(L.Settings.clearLoginHelp))"), "said once, in the dialog")
        try assertOnlyCalledFromConfirmation("signOutPendingSite", in: source)
        try assertOnlyCalledFromConfirmation("clearAllLogins", in: source)
        XCTAssertTrue(source.contains("Text(localizer.t(L.Settings.clearLoginHelp))"))
        XCTAssertTrue(source.contains("Text(localizer.t(L.Settings.signOutDialogMessage))"))

        // 退出一个站点只清它自己的登录文件。
        let signOut = try XCTUnwrap(body(of: "signOutPendingSite", in: source))
        XCTAssertTrue(signOut.contains("NetscapeCookieFile.clear(at: AppSettings.siteCookieFileURL(site.key))"))
        XCTAssertTrue(signOut.contains("CookieSites.belongsToLogin(cookie, site: site, saved: saved)"))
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
        // The components sheet opens on the Settings window (where it was asked for), after
        // the draft is saved; Settings no longer closes to show it on the main window.
        let open = try XCTUnwrap(body(of: "openComponentSetup", in: source))
        XCTAssertTrue(open.contains("guard commitDraftImmediately() else { return }"))
        XCTAssertTrue(open.contains("showComponentSetup = true"))
        XCTAssertFalse(open.contains("closeSettingsRevealingMainWindow"))
        XCTAssertEqual(source.components(separatedBy: "openComponentSetup()").count - 1, 2,
                       "组件面板只由按钮打开：一次定义、一次调用")
        let view = try settingsFile("SettingsView.swift")
        XCTAssertTrue(view.contains("DependencySetupSheet(model: model, onClose: { showComponentSetup = false })"))
        XCTAssertTrue(view.contains("ComponentDetailsSheet(service: model.components"))
        // ffmpeg is only mentioned when it needs something.
        let components = try XCTUnwrap(body(of: "componentsSection", in: source))
        XCTAssertTrue(components.contains("if model.components.ffmpegRowState.offersInstall {"))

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

        // Deleting every model moved to the Recognition page, where the models are (spec 2.27);
        // Storage keeps only the cache.
        XCTAssertEqual(source.components(separatedBy: ".confirmationDialog(").count - 1, 1)
        try assertOnlyCalledFromConfirmation("clearRecognitionCache", in: source)
        XCTAssertFalse(source.contains("deleteAllLocalRecognitionAssets"))
        let recognition = try settingsFile("SettingsRecognitionPane.swift")
        try assertOnlyCalledFromConfirmation("deleteAllLocalRecognitionAssets", in: recognition)

        // 已下载的视频在这里只显示大小（「保存位置」下的「已用」）；删除只在资料库里逐个进行，
        // 才知道有没有任务在用。
        XCTAssertFalse(source.contains("trashItem"))
        XCTAssertTrue(source.contains("ViewModel.appDownloadsDirectory"))
        let location = try XCTUnwrap(body(of: "saveLocationSection", in: source))
        XCTAssertTrue(location.contains("storageSizes[\"downloads\"].map { localizer.t(L.Settings.storageUsed, formattedSize($0)) }"))
        XCTAssertFalse(location.contains("Button(role: .destructive"))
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
        XCTAssertTrue(section.contains("updater.updateAvailable ? L.Update.viewUpdate : L.Update.check"),
                      "有新版本时同一个按钮换成「查看更新…」，不另加一行")
        XCTAssertTrue(section.contains("updater.taskBlock.visibleCount"),
                      "被任务挡住时的提示按当前任务数显示，不是点击那一刻的文字")
        XCTAssertTrue(source.contains("L.Update.check"))
        // 版本说明改在「帮助」菜单。
        XCTAssertTrue(try settingsFile("App.swift").contains("Button(localizer.t(L.Update.openReleases)) { model.updater.openReleasesPage() }"))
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
