import XCTest
import MoongateMobileCore

/// The download-first entry points live in the app target, so these source
/// boundaries protect their product contract without inventing a second UI
/// test harness just for SwiftUI sheets.
final class DownloadFirstFlowBoundaryTests: XCTestCase {
    /// The old New Download sheet is gone. What its source tests protected now
    /// lives in the add popover and is covered by behaviour tests: one subtitle
    /// choice mapped to an existing task configuration and an immediate start
    /// (AddTests), and a matching fix for each failure (MainWindowTests). The
    /// copy it used is still shared, so its translations stay checked here.
    func testDownloadCopyIsTranslatedAndNeverMentionsTheWaitingQueue() {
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

    func testOnboardingIsOneCalmWelcomeSheet() throws {
        let view = try onboardingSource()
        let root = try contentViewSource()

        XCTAssertTrue(root.contains("DownloadFirstOnboardingView(model: model)"),
                      "欢迎页由根视图呈现")
        XCTAssertFalse(root.contains("struct DownloadFirstOnboardingView"),
                       "欢迎页有自己的文件")
        XCTAssertFalse(view.contains("OnboardingStep"), "欢迎页只有一屏，没有步骤")
        XCTAssertTrue(view.contains("localizer.t(L.Onboarding.welcomeTitle)"))
        XCTAssertTrue(view.contains("localizer.t(L.Onboarding.welcomeSubtitle)"))
        XCTAssertTrue(view.contains("localizer.t(L.Onboarding.saveLocation)"))
        XCTAssertTrue(view.contains("localizer.t(L.Onboarding.start)"))
        XCTAssertEqual(view.components(separatedBy: "Picker(").count - 1, 1,
                       "欢迎页最多只有「字幕」这一个选择")
        XCTAssertTrue(view.contains("Picker(localizer.t(L.Download.subtitleResult), selection: $subtitleOutcome)"))
        XCTAssertEqual(view.components(separatedBy: ".buttonStyle(.borderedProminent)").count - 1, 1,
                       "只有一个主按钮")

        for forbidden in [
            "PreparationCenter", "onboardingAuthToken", "APIConfigEditor", "SecureField",
            "TranscriptionModelPicker", "localASR", "cloudASR", "translationEngine =",
            "requestAuthorization", "URLSession",
        ] {
            XCTAssertFalse(view.contains(forbidden), "欢迎页不应出现 \(forbidden)")
        }
        for key in [
            L.Onboarding.welcomeTitle, L.Onboarding.welcomeSubtitle, L.Onboarding.saveLocation,
            L.Onboarding.showSaveLocation, L.Onboarding.subtitleFooter, L.Onboarding.componentsMissing,
            L.Onboarding.componentsSetUp, L.Onboarding.start,
        ] {
            for language in ResolvedLanguage.allCases {
                let copy = LocalizedStrings.string(key, language: language)
                XCTAssertNotEqual(copy, key)
                for jargon in ["whisper", "vad", "runtime", "yt-dlp", "ffmpeg", "homebrew", "api"] {
                    XCTAssertFalse(copy.lowercased().contains(jargon), "欢迎页文案不出现工程术语：\(copy)")
                }
                XCTAssertFalse(copy.contains("!") || copy.contains("！"))
            }
        }
        XCTAssertEqual(LocalizedStrings.string(L.Onboarding.start, language: .zhHans), "开始使用")
    }

    func testOnboardingWritesOnlyWhatWasChangedAndNeverInstallsSilently() throws {
        let view = try onboardingSource()
        let finish = try XCTUnwrap(section(
            in: view,
            from: "private func finish(openComponentSetup: Bool)",
            to: "private var systemTranslationDefault"
        ))
        let check = try XCTUnwrap(section(
            in: view,
            from: "private func checkComponents()",
            to: "private func finish"
        ))

        XCTAssertTrue(finish.contains("if subtitleOutcome == initialSubtitleOutcome {"))
        XCTAssertTrue(finish.contains("model.acknowledgeOnboardingKeepingCurrentDefaults()"),
                      "什么都没改时只确认欢迎页，不重写已有默认项")
        XCTAssertTrue(finish.contains("model.commitOnboardingDefaultEdits("),
                      "只提交用户明确改过的那一项")
        XCTAssertTrue(finish.contains("translationTargetLanguage: nil"))
        XCTAssertTrue(finish.contains("guard saved, openComponentSetup else { return }"))
        XCTAssertTrue(finish.contains("model.showDependencySetup = true"),
                      "组件安装走既有的安装窗，由用户在那里确认")

        XCTAssertTrue(view.contains("if componentsMissing {"),
                      "组件入口只在确实缺少时出现")
        XCTAssertTrue(check.contains("DependencySetup.check()"))
        XCTAssertTrue(check.contains("DependencySetup.missingRequired(from: components)"))
        for sideEffect in ["install(", "runBrew", "Process(", "showDependencySetup"] {
            XCTAssertFalse(check.contains(sideEffect), "检查组件不能顺手安装或弹窗：\(sideEffect)")
        }
        XCTAssertEqual(view.components(separatedBy: "finish(openComponentSetup: true)").count - 1, 1)
        XCTAssertTrue(view.contains("Button(localizer.t(L.Onboarding.componentsSetUp))"))
    }

    private func onboardingSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/OnboardingView.swift"))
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
