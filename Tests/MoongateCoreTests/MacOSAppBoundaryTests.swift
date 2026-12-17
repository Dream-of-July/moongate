import XCTest

final class MacOSAppBoundaryTests: XCTestCase {
    func testSettingsCommandOpensTheSettingsWindow() throws {
        let source = try appSource()
        let commandBody = try XCTUnwrap(functionBody(prefix: "private struct SettingsCommandButton", in: source))

        XCTAssertTrue(source.contains("CommandGroup(replacing: .appSettings)"))
        XCTAssertTrue(commandBody.contains("model.showSettings = true"))
        XCTAssertTrue(commandBody.contains("openWindow(id: \"settings\")"),
                      "主窗口关着、或设置窗口被挡在后面时，⌘, 也要能把它带到最前")
        XCTAssertTrue(commandBody.contains(".keyboardShortcut(\",\", modifiers: .command)"))
        XCTAssertFalse(commandBody.contains("SettingsView(model:"))

        // 设置是一个普通的独立窗口；关闭时复位 showSettings 并接着弹出挂起的登录 / 组件安装。
        XCTAssertTrue(source.contains("Window(localizer.t(L.App.settingsWindowTitle), id: \"settings\")"))
        XCTAssertTrue(source.contains("SettingsView(model: model)"))
        XCTAssertTrue(source.contains("model.consumePendingSettingsActions()"))
        XCTAssertFalse(source.contains("SettingsWindowAccessor"), "不再用 AppKit 改写设置窗口的按钮")
        XCTAssertFalse(source.contains("standardWindowButton"))
        XCTAssertFalse(source.contains("styleMask"))
    }

    func testMainWindowHasASensibleSizeAndStandardMenuCommands() throws {
        let source = try appSource()
        let content = try contentViewSource()
        let rootHost = try appRootHostSource()

        XCTAssertTrue(source.contains("Window(localizer.t(L.App.title), id: \"main\")"))
        XCTAssertTrue(source.contains(".defaultSize(width: 1180, height: 760)"))
        XCTAssertTrue(source.contains(".windowResizability(.contentMinSize)"))
        XCTAssertTrue(content.contains(".frame(minWidth: 980, minHeight: 560)"))

        // 新建下载 ⌘N、查找 ⌘F、设置 ⌘,、检查更新。"粘贴链接 ⇧⌘V"和 ⌘N 重复（⌘N 本来就读剪贴板），已删。
        XCTAssertTrue(source.contains("command: AppWorkspaceCommand.newDownloadRequested,\n                    key: \"n\","))
        XCTAssertFalse(source.contains("pasteLinksRequested"))
        XCTAssertFalse(source.contains("L.App.pasteLinksCommand"))
        XCTAssertTrue(source.contains("command: AppWorkspaceCommand.searchRequested,\n                    key: \"f\","))
        XCTAssertTrue(source.contains("AppWorkspaceCommand.startAllRequested"))
        XCTAssertTrue(source.contains("updater.checkForUpdates()"))
        XCTAssertTrue(source.contains(".disabled(!updater.canCheckForUpdates)"))
        XCTAssertTrue(source.contains("guard !updater.blockInstallDueToOpenTasks"),
                      "菜单和设置里的「检查更新」用同一套条件")
        XCTAssertTrue(source.contains(".disabled(!hasWaitingTasks)"),
                      "没有待开始或已暂停的任务时「全部开始」置灰")
        XCTAssertTrue(source.contains("item.isDeferredDraft || (item.isPaused && item.stage != .cancelling)"),
                      "菜单与资料库对「可以开始」的判断一致，暂停的任务也算")
        XCTAssertTrue(source.contains("isEnabled: !rootFlowIsBusy"),
                      "欢迎页、登录或组件安装占着窗口时，新建下载和查找置灰")

        // 旧的双界面开关和不标准的快捷键都不再存在。
        XCTAssertFalse(source.contains("useLibraryWorkspace"))
        XCTAssertFalse(source.contains("key: \"l\""))
        XCTAssertFalse(source.contains("keyboardShortcut(\"l\""))
        XCTAssertFalse(source.contains("pasteAndParse"))

        XCTAssertFalse(rootHost.contains("pasteLinksRequested"))
        // ⌘N 由浏览窗口的添加浮层接住（AddRequests）；添加后立即开始由 AddTests 的行为测试覆盖。
        XCTAssertFalse(rootHost.contains("RootNewDownloadSheet"), "旧的新建下载弹窗已退役")
        XCTAssertFalse(content.contains("AppWorkspaceCommand.newDownloadRequested"),
                       "根视图不再接新建下载，免得和添加浮层各弹一次")

        // 只有一个主窗口：浏览窗口，没有试用开关。
        XCTAssertTrue(content.contains("BrowseShell(model: model, workspace: libraryWorkspace, localizer: localizer)"))
        XCTAssertTrue(source.contains("BrowseCommands(localizer: localizer)"))
        for text in [source, content] {
            XCTAssertFalse(text.contains("MainWindowChoice"), "旧窗口退役后不再有界面开关")
            XCTAssertFalse(text.contains("LibraryWorkspaceView"))
            XCTAssertFalse(text.contains("InspectorCommands()"), "检查器开关由 BrowseCommands 提供")
        }
        // HIG Toolbars 把强调样式留给"完成"这类确认动作；资料库工具栏的"＋"是普通单色按钮（12-14 决定）。
        let shell = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/Shell/BrowseShell.swift"))
        XCTAssertFalse(shell.contains(".glassProminent"), "主窗口工具栏不用强调色按钮")
    }

    /// D2 (12-16), widened the same day at the owner's request: every window
    /// of the app is dark (Settings, About, update windows, alerts, open and
    /// save panels, the player window), not only the main one. The app's own
    /// appearance is set once, as it finishes launching and before SwiftUI
    /// opens a window, so no window draws a light first frame. Nothing else
    /// sets an appearance: windows, sheets and panels inherit it, and nothing
    /// asks for a light look anywhere.
    func testTheWholeAppIsDarkFromLaunchAndNothingSetsAnotherAppearance() throws {
        let source = try appSource()
        XCTAssertTrue(source.contains("static let name: NSAppearance.Name = .darkAqua"))
        XCTAssertTrue(source.contains("app.appearance = NSAppearance(named: name)"))
        let willFinish = try XCTUnwrap(functionBody(prefix: "func applicationWillFinishLaunching", in: source))
        XCTAssertTrue(willFinish.contains("AppAppearance.apply(to: NSApp)"), "Before the first window")
        XCTAssertEqual(source.components(separatedBy: "AppAppearance.apply(").count - 1, 1, "Set once")

        let root = packageRoot().appendingPathComponent("Sources").appendingPathComponent("Moongate")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let name = file.lastPathComponent
            // Window and app appearances: only `AppAppearance` sets one.
            XCTAssertEqual(text.components(separatedBy: ".appearance = NSAppearance(").count - 1,
                           name == "App.swift" ? 1 : 0, name)
            XCTAssertFalse(text.contains("NSApp.appearance ="), name)
            XCTAssertFalse(text.contains("NSApplication.shared.appearance ="), name)
            XCTAssertFalse(text.contains(".preferredColorScheme("), "\(name): the app's appearance is enough")
            for light in ["named: .aqua", "named: .vibrantLight", "colorScheme, .light", "ColorScheme.light"] {
                XCTAssertFalse(text.contains(light), "\(name) asks for a light look")
            }
        }
    }

    func testRootPresentsOneSheetAtATimeAndLosesNone() throws {
        let content = try contentViewSource()

        XCTAssertEqual(content.components(separatedBy: ".sheet(").count - 1, 1,
                       "根视图只有一个 sheet 出口，同一时间只会呈现一张")
        XCTAssertTrue(content.contains(".sheet(item: $presentedSheet, onDismiss: { reconcileSheets() })"),
                      "前一张收起后接着呈现排队中的下一张")
        XCTAssertFalse(content.contains("Onboarding"), "the welcome sheet is retired")
        // 组件窗的进度区出现 / 收起时 sheet 要跟着变高：系统默认尺寸会这样做，
        // 而 .presentationSizing(.fitted) 只改上下限、窗口不动（macOS 26 实测）。
        XCTAssertFalse(content.contains(".presentationSizing("), "根 sheet 用系统默认尺寸")
        XCTAssertFalse(content.contains("sheetFollowsContentHeight"), "macOS 26 起不再需要自己改 sheet 高度")
        for hosted in [
            "DependencySetupSheet(model: model)",
            "LoginSheet(",
        ] {
            XCTAssertTrue(content.contains(hosted), "\(hosted) 由根视图呈现")
        }

        let reconcile = try XCTUnwrap(functionBody(prefix: "private func reconcileSheets", in: content))
        XCTAssertTrue(reconcile.contains("if !isRequested(current) {"))
        XCTAssertTrue(reconcile.contains("presentedSheet = nextSheet()"))

        let closed = try XCTUnwrap(functionBody(prefix: "private func sheetDidChange", in: content))
        XCTAssertTrue(closed.contains("model.cancelLogin()"))
        XCTAssertTrue(closed.contains("model.closeDependencySetup()"))
    }

    func testNotificationPermissionWaitsForTheFirstDownload() throws {
        let source = try appSource()
        let content = try contentViewSource()

        let launch = try XCTUnwrap(functionBody(prefix: "func applicationDidFinishLaunching", in: source))
        XCTAssertFalse(launch.contains("requestCompletionNotificationAuthorization"),
                       "不在启动时弹通知权限对话框")
        XCTAssertFalse(launch.contains("requestAuthorization"))
        XCTAssertTrue(launch.contains("CookieMigration.migrateGlobalToPerSite("))

        let request = try XCTUnwrap(functionBody(prefix: "private func requestNotificationAuthorizationIfNeeded", in: content))
        XCTAssertTrue(request.contains("guard hasTasks, !didRequestNotificationAuthorization else { return }"))
        XCTAssertTrue(request.contains("AppDelegate.requestCompletionNotificationAuthorization()"))
    }

    func testNewDownloadStartsImmediatelyAndSurfacesEveryBlocker() throws {
        let viewModel = try viewModelSource()

        XCTAssertFalse(viewModel.contains("func enqueueDeferredDrafts"),
                       "新建下载不再产生需要二次点击的待开始任务")
        XCTAssertFalse(viewModel.contains("deferredBatchAddedCount"))

        let start = try XCTUnwrap(functionBody(prefix: "func startNewDownloads", in: viewModel))
        XCTAssertTrue(start.contains("hydrateCredentials()"),
                      "立即开始会冻结设置快照，必须先补齐凭证")
        XCTAssertTrue(start.contains("burnerComponentMissing(for: mode)"))
        XCTAssertTrue(start.contains("recovery: .components"),
                      "缺组件时返回可操作的原因并保留链接，而不是静默返回")
        XCTAssertFalse(start.contains("dependenciesReady("),
                       "Sheet 还开着时不能在它背后再弹一张窗")
        XCTAssertTrue(start.contains("await work.value"),
                      "Sheet 读取结构化结果，而不是监听提示文案")

        let batch = try XCTUnwrap(functionBody(prefix: "private func resolveAndStart", in: viewModel))
        XCTAssertTrue(batch.contains("startImmediately: true"))
        XCTAssertTrue(batch.contains("queuedConfiguration.outputFormat"))
        XCTAssertTrue(batch.contains("queued.isDeferredDraft"),
                      "队列拒绝启动时必须把原因交还界面")
        XCTAssertTrue(batch.contains("Self.blockedStartIssue(for: queued, urlString: urlString)"))
        XCTAssertTrue(batch.contains("Self.newDownloadIssue(for: error, urlString: urlString, title: knownTitle)"),
                      "每条链接保留自己的失败原因")
        XCTAssertFalse(batch.contains("failedHosts"))
        XCTAssertFalse(batch.contains("blockIfTranslationNotReady("),
                       "翻译没准备好不能让链接变成解析失败")
        XCTAssertTrue(batch.contains("await translationNotReadyReason("))
        XCTAssertTrue(batch.contains("recovery: .translationSettings"))

        let launch = try XCTUnwrap(functionBody(prefix: "private func launchBatch", in: viewModel))
        XCTAssertTrue(launch.contains("queuedConfiguration.applying(to: settings)"))
        XCTAssertTrue(launch.contains("queuedConfiguration.subtitleSourcePolicy"))

        let issue = try XCTUnwrap(functionBody(prefix: "static func newDownloadIssue(for error: Error", in: viewModel))
        XCTAssertTrue(issue.contains("case .loginRequired(let site):"))
        XCTAssertTrue(issue.contains("case .siteCookieRequired(let site, let failedURL, let reason):"))
        XCTAssertTrue(issue.contains("recovery: .login(site: site"))
        XCTAssertTrue(issue.contains("case .binaryNotFound(let name):"))
        XCTAssertTrue(issue.contains("LinkFailureClassifier.sanitizedReason("),
                      "显示给用户的原因必须先脱敏")
    }

    /// The retry after a fix is covered by behaviour tests in AddTests. What
    /// stays here is the privacy rule of the sign-in check.
    func testTheSignInCheckComparesOnlyTheCookieFilesDate() throws {
        let viewModel = try viewModelSource()
        let stamp = try XCTUnwrap(functionBody(prefix: "static func loginJarStamp", in: viewModel))
        XCTAssertTrue(stamp.contains(".modificationDate"))
        XCTAssertFalse(stamp.contains("contentsOf"), "只比较修改时间，绝不读取 Cookie 内容")

        let queue = try queueManagerSource()
        let retry = try XCTUnwrap(functionBody(prefix: "func retryFailedNeedingLogin", in: queue))
        XCTAssertTrue(retry.contains("loginRetrySignal &+= 1"))
    }

    func testCapabilityFixStartsTheWaitingTaskWithoutASecondClick() throws {
        let viewModel = try viewModelSource()

        for name in [
            "func applyQueuedRecognitionFallback",
            "func refreshQueuedLocalRecognitionCapability",
            "func refreshQueuedCloudRecognitionCapability",
        ] {
            let body = try XCTUnwrap(functionBody(prefix: name, in: viewModel))
            XCTAssertTrue(body.contains("startAfterSetup(id: id, wasWaiting: wasWaiting, updated: updated)"), name)
        }
        let start = try XCTUnwrap(functionBody(prefix: "private func startAfterSetup", in: viewModel))
        XCTAssertTrue(start.contains("if updated, wasWaiting {"),
                      "只有因能力缺失而没能开始的任务才自动开始；普通待开始任务仍由用户决定")
        XCTAssertTrue(start.contains("startQueuedTask(id: id)"))
    }

    func testSwitchingAQueuedTaskBackToBestQualityRestoresTheAnalyzedFormat() throws {
        let viewModel = try viewModelSource()

        XCTAssertTrue(viewModel.contains("? (item.info.formats.first?.id ?? item.request.formatID)"))
        XCTAssertFalse(viewModel.contains("formatID: configuration.quality == \"best\" ? item.request.formatID : configuration.quality"),
                       "切回最佳画质不能沿用上一次的限高档位")
    }

    func testViewModelFlowCopyIsLocalized() throws {
        let viewModel = try viewModelSource()

        for literal in ["此记录", "云端识别字幕", "本地识别字幕", "资料库重新处理", "已创建重新处理任务", "找不到可重新处理的版本"] {
            XCTAssertFalse(viewModel.contains("\"\(literal)"), "\(literal) 应走本地化表")
        }
    }

    func testQueuedTaskStartRefreshesCredentialsWithoutReplacingTaskConfiguration() throws {
        let source = try viewModelSource()
        let start = try XCTUnwrap(functionBody(prefix: "func startQueuedTask", in: source))
        let startAll = try XCTUnwrap(functionBody(prefix: "func startAllQueuedTasks", in: source))
        let update = try XCTUnwrap(functionBody(prefix: "func updateQueuedTaskConfiguration", in: source))

        XCTAssertTrue(start.contains("hydrateCredentials()"))
        XCTAssertTrue(start.contains("queue.updateQueuedConfiguration("))
        XCTAssertTrue(start.contains("queue.start(id: id)"))
        XCTAssertTrue(startAll.contains("startQueuedTask(id:"))
        XCTAssertTrue(update.contains("item.stage == .queued"))
        XCTAssertTrue(source.contains("private func updateQueuedTaskConfiguration"))
        XCTAssertTrue(source.contains("queue.updateQueuedConfiguration("))
    }

    func testInterruptedLibraryItemRestartsWithItsStableIdentity() throws {
        let viewModel = try viewModelSource()
        let queue = try queueManagerSource()

        let restart = try XCTUnwrap(functionBody(prefix: "func restartInterruptedLibraryItem", in: viewModel))
        XCTAssertTrue(restart.contains("processBatch("))
        XCTAssertTrue(restart.contains("libraryItemID: item.id"))
        XCTAssertTrue(restart.contains("libraryVersionID: version.id"))
        XCTAssertTrue(queue.contains("libraryItemID: UUID? = nil"))
        XCTAssertTrue(queue.contains("libraryVersionID: UUID? = nil"))
    }

    func testReprocessDefersLocalASRReadinessToItsFrozenTaskSettings() throws {
        let source = try viewModelSource()
        let body = try XCTUnwrap(functionBody(prefix: "func enqueueLibraryReprocess", in: source))

        // The global generator can still represent the previous selected
        // model. Let QueueManager inspect this task's validated snapshot so
        // an unavailable replacement stays queued with a recovery message.
        XCTAssertFalse(body.contains("subtitleKind == .localASR, !queue.hasLocalASRGenerator"))
        XCTAssertTrue(body.contains("subtitleKind == .cloudASR, !queue.hasCloudASRGenerator"))
        XCTAssertTrue(body.contains("openCloudASRSettings()"))
        XCTAssertTrue(body.contains("taskConfiguration.applying(to: taskSettings)"))
    }

    func testReprocessValidatesAChangedLocalASRModelBeforeEnqueueing() throws {
        let source = try viewModelSource()
        let body = try XCTUnwrap(functionBody(prefix: "func enqueueLibraryReprocess", in: source))

        // 重新处理不能只改 localASRModelID 而沿用旧路径，否则 UI 会显示新模型、
        // 实际却静默运行旧模型。必须复用待开始任务的受校验配置路径。
        XCTAssertTrue(body.contains("let taskConfiguration = QueuedProcessingConfiguration("))
        XCTAssertTrue(body.contains("transcriptionModel: requiresASR ? configuration.transcriptionModel : nil"))
        XCTAssertTrue(body.contains("taskConfiguration.applying(to: taskSettings)"))
        XCTAssertFalse(body.contains("taskSettings.localASRModelID = transcriptionModel"))

        let configuration = try XCTUnwrap(body.range(of: "let taskConfiguration = QueuedProcessingConfiguration("))
        let enqueue = try XCTUnwrap(body.range(of: "queue.enqueueReprocess("))
        XCTAssertLessThan(
            configuration.lowerBound,
            enqueue.lowerBound,
            "模型路径必须在重新处理任务入队前解析；未知或未安装模型应保持为无路径的待开始任务"
        )
    }

    /// Recognizing again never hands the pipeline the earlier recognized subtitles (it
    /// would reuse them), on both copy paths; a reprocess that keeps them says which model
    /// made them; an untouched model that cannot run falls back before the task is built.
    func testReprocessThatRecognizesAgainLeavesTheOldRecognitionBehind() throws {
        let source = try viewModelSource()
        let body = try XCTUnwrap(functionBody(prefix: "func enqueueLibraryReprocess", in: source))

        XCTAssertTrue(body.contains("dropsRecognizedSubtitles: requiresASR"))
        XCTAssertTrue(body.contains("if requiresASR, ReprocessWorkspace.isRecognitionOutput(artifact) { return nil }"))
        XCTAssertTrue(body.contains("inheritedTranscriptionModel: requiresASR ? nil : sourceVersion.processing.configuration.transcriptionModel"))

        let fallback = try XCTUnwrap(body.range(of: "QueuedProcessingConfiguration.reprocessTranscriptionModel("))
        let configuration = try XCTUnwrap(body.range(of: "let taskConfiguration = QueuedProcessingConfiguration("))
        XCTAssertLessThan(fallback.lowerBound, configuration.lowerBound)
    }

    /// 取消 first (Return lands on it), 退出 second and destructive; Esc is wired to
    /// 取消 too, because NSAlert only gives Esc to a button titled "Cancel".
    func testAbortConfirmationCancelsOnReturnAndEscAndMarksQuitDestructive() throws {
        let source = try appSource()
        let body = try XCTUnwrap(functionBody(prefix: "private func confirmAbortDownload", in: source))

        XCTAssertTrue(body.contains("alert.informativeText ="))
        XCTAssertTrue(body.contains("alert.informativeText = confirmation.informativeText"))
        XCTAssertTrue(body.contains("return alert.runModal() == .alertSecondButtonReturn"))

        let cancelButton = try XCTUnwrap(body.range(of: "let cancel = alert.addButton(withTitle: localizer.t(L.Common.cancel))"))
        let quitButton = try XCTUnwrap(body.range(of: "let quit = alert.addButton(withTitle: localizer.t(L.App.abortTasks))"))
        let quitReturn = try XCTUnwrap(body.range(of: ".alertSecondButtonReturn"))
        XCTAssertLessThan(cancelButton.lowerBound, quitButton.lowerBound)
        XCTAssertLessThan(quitButton.lowerBound, quitReturn.lowerBound)
        XCTAssertTrue(body.contains("quit.hasDestructiveAction = true"))

        // Esc (key code 53) on this alert clicks 取消; the monitor is removed afterwards.
        XCTAssertTrue(body.contains("NSEvent.addLocalMonitorForEvents(matching: .keyDown)"))
        XCTAssertTrue(body.contains("event.keyCode == 53, event.window === alert.window"))
        XCTAssertTrue(body.contains("cancel.performClick(nil)"))
        XCTAssertTrue(body.contains("NSEvent.removeMonitor(escapeMonitor)"))

        // The wording moved into QuitConfirmation, which is checked by behaviour below.
        let messageBody = try XCTUnwrap(functionBody(prefix: "private func quitConfirmation", in: source))
        XCTAssertTrue(messageBody.contains("LocalRecognitionModelDownload.shared.isRunning"))
    }

    private func appSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Moongate")
            .appendingPathComponent("App.swift"))
    }

    private func contentViewSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Moongate")
            .appendingPathComponent("ContentView.swift"))
    }

    private func appRootHostSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Moongate")
            .appendingPathComponent("AppRootHost.swift"))
    }

    private func viewModelSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Moongate")
            .appendingPathComponent("ViewModel.swift"))
    }

    private func queueManagerSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateCore")
            .appendingPathComponent("Pipeline")
            .appendingPathComponent("PipelineRunner.swift"))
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
}
