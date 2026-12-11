import XCTest
import MoongateMobileCore

/// The download-first entry points live in the app target, so these source
/// boundaries protect their product contract without inventing a second UI
/// test harness just for SwiftUI sheets.
final class DownloadFirstFlowBoundaryTests: XCTestCase {
    func testNewDownloadDefaultPathIsLinksPlusOneSubtitleChoice() throws {
        let source = try appRootHostSource()
        let defaultPath = try XCTUnwrap(section(
            in: source,
            from: "var body: some View {",
            to: "DisclosureGroup(localizer.t(L.Download.moreOptions)"
        ))
        let moreOptions = try XCTUnwrap(section(
            in: source,
            from: "private var moreOptions: some View {",
            to: "private func optionRow"
        ))

        XCTAssertTrue(source.contains("@State private var draft: DownloadOptionsDraft"))
        XCTAssertTrue(defaultPath.contains("Picker(localizer.t(L.Download.subtitleResult), selection: $draft.subtitleOutcome)"),
                      "默认路径只保留「字幕」这一个结果选择")
        XCTAssertTrue(defaultPath.contains("DownloadSubtitleOutcome.allCases"))
        for hidden in ["L.Download.quality)", "L.Download.outputFormat)", "L.Download.targetLanguage)", "L.Download.subtitleStyle)"] {
            XCTAssertFalse(defaultPath.contains("Picker(localizer.t(\(hidden)"), "\(hidden) 应收在「更多选项」里")
            XCTAssertTrue(moreOptions.contains("Picker(localizer.t(\(hidden)"))
        }
        XCTAssertTrue(moreOptions.contains("if draft.showsTranslationOptions"),
                      "目标语言只在选择了翻译结果时出现")
        XCTAssertTrue(moreOptions.contains("if draft.subtitleOutcome == .embeddedTranslation"),
                      "字幕样式只在嵌入翻译字幕时出现")
        XCTAssertTrue(source.contains("let configuration = draft.queuedConfiguration()"),
                      "提交时必须把人话选项映射回既有的任务配置")
        XCTAssertFalse(source.contains("TranscriptionModelPicker"),
                       "识别模型不属于新建下载")
        XCTAssertFalse(source.contains("DownloadRecognitionChoice"),
                       "识别方式不属于新建下载")
        XCTAssertFalse(defaultPath.contains("bv*[height") || moreOptions.contains("bv*[height"),
                       "下载器的选择表达式不能出现在界面路径里")
        XCTAssertFalse(source.contains("本地识别（Whisper）"))
        XCTAssertFalse(source.contains("L.SplitLayout.addSheetHint"))
    }

    func testNewDownloadPrimaryActionIsDownloadAndStartsImmediately() throws {
        let source = try appRootHostSource()

        XCTAssertTrue(source.contains("localizer.t(L.Download.download)"))
        XCTAssertTrue(source.contains("await model.startNewDownloads(from: text, configuration: configuration)"),
                      "确认后直接解析并开始，不再进入待开始队列")
        XCTAssertTrue(source.contains(".keyboardShortcut(.defaultAction)"))
        XCTAssertTrue(source.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertTrue(source.contains(".disabled(isSubmitting || linkCount == 0)"),
                      "没有有效链接时不能点下载")
        XCTAssertTrue(source.contains("L.Download.resolvingProgress"))
        XCTAssertTrue(source.contains("if result.isCompleteSuccess {"))
        XCTAssertTrue(source.contains("urlText = result.remainingLinks.joined(separator: \"\\n\")"),
                      "已开始的链接移出输入框，失败的留下以便一键重试")
        XCTAssertTrue(source.contains("model.clipboardLinksForNewDownload()"),
                      "输入框为空时用剪贴板里的链接预填")
        XCTAssertFalse(source.contains("enqueueDeferredDrafts"))
        XCTAssertFalse(source.contains(".onChange(of: model.enqueueNotice)"),
                       "完成与否读取结构化结果，不再监听提示文案")
        for key in [L.Download.download, L.Download.moreOptions, L.Download.resolvingProgress] {
            for language in ResolvedLanguage.allCases {
                XCTAssertNotEqual(LocalizedStrings.string(key, language: language), key)
            }
        }
        XCTAssertEqual(LocalizedStrings.string(L.Download.download, language: .zhHans), "下载")
        XCTAssertEqual(LocalizedStrings.format(L.Download.resolvingProgress, language: .zhHans, [2, 3]), "正在解析 2/3…")
        for language in ResolvedLanguage.allCases {
            for key in [L.Download.multipleLinksHint, L.Main.batchAdded] {
                let copy = LocalizedStrings.string(key, language: language)
                XCTAssertFalse(copy.contains("待开始") || copy.contains("待開始") || copy.lowercased().contains("queue"),
                               "新建下载的文案不再提待开始队列：\(copy)")
            }
        }
    }

    func testNewDownloadFailuresOfferAMatchingRecovery() throws {
        let source = try appRootHostSource()
        let perform = try XCTUnwrap(section(
            in: source,
            from: "private func perform(_ issue: NewDownloadIssue)",
            to: "private func dismissIfNothingIsLeft"
        ))
        let titles = try XCTUnwrap(section(
            in: source,
            from: "private func actionTitle(for recovery: NewDownloadIssue.Recovery)",
            to: "private func perform"
        ))

        XCTAssertTrue(titles.contains("L.Download.actionLogin"))
        XCTAssertTrue(titles.contains("L.Download.actionCheckComponents"))
        XCTAssertTrue(titles.contains("L.Common.retry"))
        XCTAssertTrue(perform.contains("model.beginNewDownloadRecovery("),
                      "登录或安装组件前先交出链接与选项，回来后不用重新粘贴")
        XCTAssertTrue(perform.contains("NewDownloadCarryover(text: urlText, draft: draft, issues: issues)"))
        XCTAssertTrue(perform.contains("model.openLocalASRSettings(forQueuedTaskID: queueID)"))
        XCTAssertTrue(perform.contains("model.openCloudASRSettings(forQueuedTaskID: queueID)"))
        XCTAssertTrue(source.contains("Text(issue.reason)"))
        XCTAssertTrue(source.contains("if retriesOnAppear {"),
                      "修复成功后重新出现的 Sheet 自动重试保留的链接")
    }

    func testOnboardingIsAOptionalTwoStepEntryToTheFirstDownload() throws {
        let source = try contentViewSource()
        let onboarding = try XCTUnwrap(section(
            in: source,
            from: "private enum DownloadFirstOnboardingStep",
            to: "\n}\n"
        ))
        let view = try XCTUnwrap(section(
            in: source,
            from: "private struct DownloadFirstOnboardingView",
            to: "__end_of_file__"
        ))

        XCTAssertTrue(onboarding.contains("case welcome"))
        XCTAssertTrue(onboarding.contains("case defaults"))
        XCTAssertFalse(onboarding.contains("case readiness"))
        XCTAssertFalse(onboarding.contains("case subtitleSource"))
        XCTAssertFalse(onboarding.contains("case translationMethod"))

        XCTAssertTrue(source.contains("DownloadFirstOnboardingView(model: model)"))
        XCTAssertTrue(view.contains("Button(localizer.t(L.Onboarding.addFirstVideo))"))
        XCTAssertTrue(view.contains("localizer.t(L.Onboarding.configureDownloadDefaults)"))
        XCTAssertTrue(view.contains("localizer.t(L.Onboarding.setDefaultsLater)"))
        XCTAssertTrue(view.contains("model.acknowledgeOnboardingKeepingCurrentDefaults()"),
                      "欢迎页必须只确认 onboarding，不重写用户已有默认项")
        XCTAssertTrue(view.contains("model.commitOnboardingDefaultEdits("),
                      "只有默认项页才提交用户明确编辑的结果")
        XCTAssertTrue(view.contains("AppWorkspaceCommand.newDownloadRequested"),
                      "主操作完成 onboarding 后必须直接进入新建下载")
        XCTAssertFalse(view.contains("PreparationCenterView"))
        XCTAssertFalse(view.contains("showPreparationCenter"))
        XCTAssertFalse(view.contains("onboardingAuthToken"))
        XCTAssertFalse(view.contains("APIConfigEditor"))
    }

    func testWelcomeAcknowledgesWithoutWritingDefaultsAndDefaultsRevealTranslationOnlyWhenNeeded() throws {
        let source = try contentViewSource()
        let welcome = try XCTUnwrap(section(
            in: source,
            from: "private var welcomeContent",
            to: "private var defaultsContent"
        ))
        let defaults = try XCTUnwrap(section(
            in: source,
            from: "private var defaultsContent",
            to: "private func finish"
        ))
        let acknowledgement = try XCTUnwrap(section(
            in: source,
            from: "private func acknowledgeOnboarding",
            to: "private func commitDefaults"
        ))

        XCTAssertTrue(welcome.contains("acknowledgeOnboarding(openNewDownload:"))
        XCTAssertFalse(welcome.contains("commitOnboardingDefaultEdits("))
        XCTAssertFalse(welcome.contains("lastSubtitleMode"))
        XCTAssertTrue(acknowledgement.contains("model.acknowledgeOnboardingKeepingCurrentDefaults()"))
        XCTAssertFalse(acknowledgement.contains("commitOnboardingDefaultEdits("))
        XCTAssertTrue(defaults.contains("if needsTranslationDefaults"))
        XCTAssertTrue(defaults.contains("Picker(localizer.t(L.Onboarding.translateTo)"))
        XCTAssertTrue(defaults.contains("Toggle(localizer.t(L.Onboarding.useSystemTranslation)"))
    }

    private func appRootHostSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/AppRootHost.swift"))
    }

    private func contentViewSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/ContentView.swift"))
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func section(in source: String, from: String, to: String) -> String? {
        guard let start = source.range(of: from) else { return nil }
        let tail = source[start.lowerBound...]
        guard let end = tail.range(of: to) else { return String(tail) }
        return String(source[start.lowerBound..<end.lowerBound])
    }
}
