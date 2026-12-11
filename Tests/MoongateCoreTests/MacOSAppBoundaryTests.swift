import XCTest

final class MacOSAppBoundaryTests: XCTestCase {
    func testAppSettingsCommandOpensStandaloneSettingsWindow() throws {
        let source = try appSource()
        let commandBody = try XCTUnwrap(functionBody(prefix: "CommandGroup(replacing: .appSettings)", in: source))

        XCTAssertTrue(source.contains(".commands {"))
        XCTAssertTrue(source.contains("CommandGroup(replacing: .appSettings)"))
        XCTAssertTrue(commandBody.contains("model.showSettings = true"))
        XCTAssertTrue(commandBody.contains(".keyboardShortcut(\",\", modifiers: .command)"))
        // 不使用 SwiftUI 的 Settings 场景（那是 preferences 风格）；命令本身也不直接构造 SettingsView。
        XCTAssertFalse(source.contains("Settings {"))
        XCTAssertFalse(commandBody.contains("SettingsView(model:"))
        // 11c：设置改为独立 Window 场景，只保留红灯关闭；关闭时复位 showSettings 并消费挂起动作。
        XCTAssertTrue(source.contains("Window(localizer.t(L.App.settingsWindowTitle), id: \"settings\")"))
        XCTAssertTrue(source.contains("SettingsView(model: model)"))
        XCTAssertTrue(source.contains("SettingsWindowAccessor()"))
        XCTAssertTrue(source.contains("standardWindowButton(.miniaturizeButton)?.isHidden = true"))
        XCTAssertTrue(source.contains("standardWindowButton(.zoomButton)?.isHidden = true"))
        XCTAssertTrue(source.contains("window.styleMask.remove([.miniaturizable, .resizable])"))
        XCTAssertTrue(source.contains("model.consumePendingSettingsActions()"))
    }

    func testLibraryWorkspaceWindowAndCommandsHaveNativeFallbacks() throws {
        let source = try appSource()
        let content = try contentViewSource()
        let rootHost = try appRootHostSource()

        XCTAssertTrue(source.contains(".defaultSize(width: 1440, height: 900)"))
        XCTAssertTrue(source.contains(".windowResizability(.contentMinSize)"))
        XCTAssertTrue(content.contains(".frame(minWidth: 900, minHeight: 640)"))

        XCTAssertTrue(source.contains("AppWorkspaceCommand.newDownloadRequested"))
        XCTAssertTrue(source.contains(".keyboardShortcut(\"n\", modifiers: .command)"))
        XCTAssertTrue(source.contains("AppWorkspaceCommand.searchRequested"))
        XCTAssertTrue(source.contains(".keyboardShortcut(\"f\", modifiers: .command)"))
        XCTAssertTrue(source.contains("Toggle(localizer.t(L.Library.workspaceToggle)"),
                      "新布局必须保留菜单级 legacy fallback")
        XCTAssertTrue(rootHost.contains("await model.startNewDownloads(from: text, configuration: configuration)"),
                      "⌘N 的新建下载 sheet 确认后直接开始下载")
    }

    func testSearchCommandKeepsLegacyFallbackFunctional() throws {
        let source = try appSource()
        XCTAssertTrue(source.contains("if useLibraryWorkspace {\n                    Button(localizer.t(L.Library.searchLibrary))"))
        XCTAssertTrue(source.contains("} else {\n                    Button(localizer.t(L.Main.urlInputAccessibility))"))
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
        XCTAssertTrue(batch.contains("queuedConfiguration?.outputFormat"))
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
        XCTAssertTrue(launch.contains("queuedConfiguration?.applying(to: settings)"))
        XCTAssertTrue(launch.contains("queuedConfiguration?.subtitleSourcePolicy"))

        let issue = try XCTUnwrap(functionBody(prefix: "static func newDownloadIssue(for error: Error", in: viewModel))
        XCTAssertTrue(issue.contains("case .loginRequired(let site):"))
        XCTAssertTrue(issue.contains("case .siteCookieRequired(let site, let failedURL, let reason):"))
        XCTAssertTrue(issue.contains("recovery: .login(site: site"))
        XCTAssertTrue(issue.contains("case .binaryNotFound(let name):"))
        XCTAssertTrue(issue.contains("LinkFailureClassifier.sanitizedReason("),
                      "显示给用户的原因必须先脱敏")
    }

    func testNewDownloadRecoveryKeepsLinksAndRetriesAfterLogin() throws {
        let viewModel = try viewModelSource()
        let queue = try queueManagerSource()

        let begin = try XCTUnwrap(functionBody(prefix: "func beginNewDownloadRecovery", in: viewModel))
        XCTAssertTrue(begin.contains("newDownloadCarryover = kept"))
        XCTAssertTrue(begin.contains("self.openLoginForQueueItem(site: site, loginURL: url)"),
                      "登录走既有的站点登录窗")
        XCTAssertTrue(begin.contains("self.showDependencySetup = true"),
                      "组件问题走既有的组件安装窗")

        let ended = try XCTUnwrap(functionBody(prefix: "private func newDownloadRecoveryDidEnd", in: viewModel))
        XCTAssertTrue(ended.contains("carryover.retriesAutomatically = self.newDownloadRecoverySucceeded(pending)"))
        XCTAssertTrue(ended.contains("AppWorkspaceCommand.newDownloadRequested"),
                      "修复流程结束后重新打开新建下载，链接不会丢")

        let stamp = try XCTUnwrap(functionBody(prefix: "private static func loginJarStamp", in: viewModel))
        XCTAssertTrue(stamp.contains(".modificationDate"))
        XCTAssertFalse(stamp.contains("contentsOf"), "只比较修改时间，绝不读取 Cookie 内容")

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

    func testNewDownloadSheetKeepsAsyncResolutionFeedbackVisible() throws {
        let rootHost = try appRootHostSource()
        let viewModel = try viewModelSource()

        XCTAssertTrue(rootHost.contains("@State private var isSubmitting"))
        XCTAssertTrue(rootHost.contains("model.newDownloadProgress"))
        XCTAssertTrue(rootHost.contains("localizer.t(L.Download.resolvingLinks)"))
        XCTAssertTrue(rootHost.contains(".interactiveDismissDisabled(isSubmitting)"))
        XCTAssertTrue(viewModel.contains("@Published private(set) var newDownloadProgress: NewDownloadProgress?"))
        XCTAssertTrue(viewModel.contains("newDownloadProgress = NewDownloadProgress(current: index + 1, total: urls.count)"))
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

    func testAbortConfirmationExplainsChoicesWithoutChangingButtonsOrReturnMapping() throws {
        let source = try appSource()
        let body = try XCTUnwrap(functionBody(prefix: "private func confirmAbortDownload", in: source))

        XCTAssertTrue(body.contains("alert.informativeText ="))
        XCTAssertTrue(body.contains("localizer.t(L.App.abortInformativeText)"))
        XCTAssertTrue(body.contains("localizer.t(L.App.keepTasks)"))
        XCTAssertTrue(body.contains("localizer.t(L.App.abortTasks)"))
        XCTAssertTrue(body.contains("return alert.runModal() == .alertSecondButtonReturn"))

        let keepButton = try XCTUnwrap(body.range(of: "alert.addButton(withTitle: localizer.t(L.App.keepTasks))"))
        let abortButton = try XCTUnwrap(body.range(of: "alert.addButton(withTitle: localizer.t(L.App.abortTasks))"))
        let abortReturn = try XCTUnwrap(body.range(of: ".alertSecondButtonReturn"))

        XCTAssertLessThan(keepButton.lowerBound, abortButton.lowerBound)
        XCTAssertLessThan(abortButton.lowerBound, abortReturn.lowerBound)

        let messageBody = try XCTUnwrap(functionBody(prefix: "private func abortConfirmationMessage", in: source))
        XCTAssertTrue(messageBody.contains("localizer.t(L.App.abortPausedTasks"))
        XCTAssertTrue(messageBody.contains("localizer.t(L.App.abortRunningTasks"))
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
            .appendingPathComponent("Moongate")
            .appendingPathComponent("QueueManager.swift"))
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
