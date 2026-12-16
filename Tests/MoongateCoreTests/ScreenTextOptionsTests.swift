import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// 画面翻译 as an option: off by default, remembered by the add popover, carried to the
/// task's own settings, and never sending a screenshot the person did not agree to.
@MainActor
final class ScreenTextOptionsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "ScreenTextOptionsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    // MARK: Settings

    func testDefaultsAreOffAskingBeforeAnyScreenshot() {
        let settings = AppSettings()
        XCTAssertFalse(settings.screenTextEnabled)
        XCTAssertEqual(settings.screenTextJudgement, .textWithScreenshots)
        XCTAssertFalse(settings.screenTextScreenshotConsentAccepted)
        XCTAssertEqual(settings.effectiveScreenTextJudgement, .textOnly, "Nothing is uploaded before the person agreed")
    }

    func testScreenshotsNeedBothTheChoiceAndTheConsent() {
        var settings = AppSettings()
        settings.screenTextScreenshotConsentAccepted = true
        XCTAssertEqual(settings.effectiveScreenTextJudgement, .textWithScreenshots)
        settings.screenTextJudgement = .textOnly
        XCTAssertEqual(settings.effectiveScreenTextJudgement, .textOnly)
        settings.screenTextJudgement = .textWithScreenshots
        settings.screenTextScreenshotConsentAccepted = false
        XCTAssertEqual(settings.effectiveScreenTextJudgement, .textOnly)
    }

    func testUnsetKeysAreNotWrittenAndSetOnesComeBack() throws {
        let untouched = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as? [String: Any]
        )
        for key in ["screenTextEnabled", "screenTextJudgement", "screenTextScreenshotConsentAccepted"] {
            XCTAssertNil(untouched[key], "\(key) must not appear in a settings file that never used it")
        }

        var settings = AppSettings()
        settings.screenTextEnabled = true
        settings.screenTextJudgement = .textOnly
        settings.screenTextScreenshotConsentAccepted = true
        let data = try JSONEncoder().encode(settings)
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(written["screenTextEnabled"] as? Bool, true)
        XCTAssertEqual(written["screenTextJudgement"] as? String, "textOnly")
        XCTAssertEqual(written["screenTextScreenshotConsentAccepted"] as? Bool, true)

        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertTrue(decoded.screenTextEnabled)
        XCTAssertEqual(decoded.screenTextJudgement, .textOnly)
        XCTAssertTrue(decoded.screenTextScreenshotConsentAccepted)
    }

    func testValuesThisBuildDoesNotKnowFallBackToTheDefaults() throws {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as? [String: Any]
        )
        object["screenTextEnabled"] = "yes"
        object["screenTextJudgement"] = "somethingNewer"
        object["screenTextScreenshotConsentAccepted"] = 7.5
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(decoded.screenTextEnabled)
        XCTAssertEqual(decoded.screenTextJudgement, .textWithScreenshots)
        XCTAssertFalse(decoded.screenTextScreenshotConsentAccepted)
    }

    // MARK: From the popover to the task

    func testTheToggleIsOffUntilSwitchedOnAndThenRemembered() {
        let settings = AppSettings()
        XCTAssertFalse(AddOptions.load(from: defaults, settings: settings).screenText)

        var options = AddOptions(targetLanguage: "zh-Hans", resolution: .best)
        XCTAssertFalse(options.screenText)
        options.screenText = true
        options.save(to: defaults)
        XCTAssertTrue(defaults.bool(forKey: "add.screenText"))
        XCTAssertTrue(AddOptions.load(from: defaults, settings: settings).screenText)
    }

    func testTheToggleIsOnlyOfferedWithATranslationLanguage() {
        XCTAssertTrue(AddOptions(targetLanguage: "en", resolution: .best).offersScreenText)
        XCTAssertFalse(AddOptions(targetLanguage: nil, resolution: .best).offersScreenText)
    }

    func testTheOptionReachesTheTasksOwnSettingsOnlyWhenItTranslates() throws {
        let settings = AppSettings()
        var options = AddOptions(targetLanguage: "zh-Hans", resolution: .best)
        options.screenText = true

        for choice in [AddChoice.subtitleFile, .burnIn] {
            let configuration = try XCTUnwrap(options.configuration(for: choice, settings: settings))
            XCTAssertTrue(configuration.screenText, "\(choice)")
            XCTAssertTrue(configuration.applying(to: settings).screenTextEnabled, "\(choice)")
        }
        let videoOnly = try XCTUnwrap(options.configuration(for: .videoOnly, settings: settings))
        XCTAssertFalse(videoOnly.screenText)
        XCTAssertFalse(videoOnly.applying(to: settings).screenTextEnabled)

        // No translation language: the subtitle is kept as it is, so there is nothing beside it.
        var untranslated = AddOptions(targetLanguage: nil, resolution: .best)
        untranslated.screenText = true
        for choice in AddChoice.allCases {
            let configuration = try XCTUnwrap(untranslated.configuration(for: choice, settings: settings))
            XCTAssertFalse(configuration.screenText, "\(choice)")
            XCTAssertFalse(configuration.applying(to: settings).screenTextEnabled, "\(choice)")
        }

        options.screenText = false
        let off = try XCTUnwrap(options.configuration(for: .burnIn, settings: settings))
        XCTAssertFalse(off.applying(to: settings).screenTextEnabled)
    }

    func testTheDraftDropsItForAnOutcomeWithoutTranslation() {
        var draft = DownloadOptionsDraft.defaults(from: AppSettings())
        XCTAssertFalse(draft.screenText)
        draft.screenText = true
        draft.subtitleOutcome = .none
        XCTAssertFalse(draft.queuedConfiguration().screenText)
        draft.subtitleOutcome = .original
        XCTAssertFalse(draft.queuedConfiguration().screenText)
        draft.subtitleOutcome = .translatedFile
        XCTAssertTrue(draft.queuedConfiguration().screenText)
    }

    func testAConfigurationNeverSwitchesItOnForAModeThatDoesNotTranslate() {
        var global = AppSettings()
        // Whatever the global settings say, the task follows its own configuration.
        global.screenTextEnabled = true
        XCTAssertFalse(QueuedProcessingConfiguration(subtitleMode: .burnIn).applying(to: global).screenTextEnabled)
        XCTAssertFalse(
            QueuedProcessingConfiguration(subtitleMode: .off, screenText: true).applying(to: global).screenTextEnabled
        )
        XCTAssertFalse(
            QueuedProcessingConfiguration(subtitleMode: .burnOriginal, screenText: true).applying(to: global).screenTextEnabled
        )
        XCTAssertTrue(
            QueuedProcessingConfiguration(subtitleMode: .srtOnly, screenText: true).applying(to: AppSettings()).screenTextEnabled
        )
    }

    func testRefreshingTheServiceKeepsWhetherTheTaskTranslatesOnScreenText() {
        var task = AppSettings()
        task.screenTextEnabled = true
        var current = AppSettings()
        current.screenTextEnabled = false

        XCTAssertTrue(
            QueuedProcessingConfiguration.refreshingServiceSettings(of: task, from: current).screenTextEnabled
        )
        task.screenTextEnabled = false
        current.screenTextEnabled = true
        XCTAssertFalse(
            QueuedProcessingConfiguration.refreshingServiceSettings(of: task, from: current).screenTextEnabled
        )
    }

    /// The task was added while screenshots were allowed; the person then switched to text
    /// only (or the consent is gone). A task that starts or is retried afterwards must not
    /// upload screenshots on the strength of its old snapshot.
    func testSwitchingToTextOnlyAfterATaskWasAddedReachesTheTask() {
        var task = AppSettings()
        task.screenTextEnabled = true
        task.screenTextJudgement = .textWithScreenshots
        task.screenTextScreenshotConsentAccepted = true
        XCTAssertEqual(task.effectiveScreenTextJudgement, .textWithScreenshots)

        var textOnly = AppSettings()
        textOnly.screenTextJudgement = .textOnly
        textOnly.screenTextScreenshotConsentAccepted = true
        var refreshed = QueuedProcessingConfiguration.refreshingServiceSettings(of: task, from: textOnly)
        XCTAssertEqual(refreshed.effectiveScreenTextJudgement, .textOnly)
        XCTAssertTrue(refreshed.screenTextEnabled)

        let noConsent = AppSettings()
        refreshed = QueuedProcessingConfiguration.refreshingServiceSettings(of: task, from: noConsent)
        XCTAssertEqual(refreshed.effectiveScreenTextJudgement, .textOnly)
        XCTAssertFalse(refreshed.screenTextScreenshotConsentAccepted)
    }

    func testALinkStillBeingAddedKeepsTheOptionAndOldFilesStayOff() throws {
        let on = QueuedProcessingConfiguration(subtitleMode: .burnIn, screenText: true)
        let data = try JSONEncoder().encode(PendingAddStore.Configuration(on))
        XCTAssertEqual(try JSONDecoder().decode(PendingAddStore.Configuration.self, from: data).queued, on)

        let off = QueuedProcessingConfiguration(subtitleMode: .burnIn)
        let offData = try JSONEncoder().encode(PendingAddStore.Configuration(off))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: offData) as? [String: Any])
        XCTAssertNil(object["screenText"], "A file that never used it is written as before")
        XCTAssertEqual(try JSONDecoder().decode(PendingAddStore.Configuration.self, from: offData).queued, off)
    }

    // MARK: The question before the first screenshot

    func testSwitchingOnAsksFirstWhenScreenshotsWouldBeSent() {
        let settings = AppSettings()
        let model = AddPopoverModel(links: [], settings: settings, defaults: defaults)

        model.setScreenText(true, settings: settings)
        XCTAssertTrue(model.isAskingScreenTextConsent)
        XCTAssertFalse(model.options.screenText, "Off until the person answered")

        // Cancel: the dialog goes away and nothing changed.
        model.isAskingScreenTextConsent = false
        XCTAssertFalse(model.options.screenText)
    }

    func testAllowingStoresTheConsentAndSwitchesOn() {
        let settings = AppSettings()
        let model = AddPopoverModel(links: [], settings: settings, defaults: defaults)
        model.setScreenText(true, settings: settings)

        let updated = model.answerScreenTextConsent(.allowScreenshots, settings: settings)

        XCTAssertTrue(updated.screenTextScreenshotConsentAccepted)
        XCTAssertEqual(updated.screenTextJudgement, .textWithScreenshots)
        XCTAssertEqual(updated.effectiveScreenTextJudgement, .textWithScreenshots)
        XCTAssertTrue(model.options.screenText)
        XCTAssertFalse(model.isAskingScreenTextConsent)
    }

    func testTextOnlySwitchesTheSettingAndUploadsNoPicture() {
        let settings = AppSettings()
        let model = AddPopoverModel(links: [], settings: settings, defaults: defaults)
        model.setScreenText(true, settings: settings)

        let updated = model.answerScreenTextConsent(.textOnly, settings: settings)

        XCTAssertEqual(updated.screenTextJudgement, .textOnly)
        XCTAssertFalse(updated.screenTextScreenshotConsentAccepted)
        XCTAssertEqual(updated.effectiveScreenTextJudgement, .textOnly)
        XCTAssertTrue(model.options.screenText)
    }

    func testNoQuestionOnceAnsweredOrWhenOnlyTextIsSent() {
        var agreed = AppSettings()
        agreed.screenTextScreenshotConsentAccepted = true
        var textOnly = AppSettings()
        textOnly.screenTextJudgement = .textOnly
        for settings in [agreed, textOnly] {
            let model = AddPopoverModel(links: [], settings: settings, defaults: defaults)
            model.setScreenText(true, settings: settings)
            XCTAssertFalse(model.isAskingScreenTextConsent)
            XCTAssertTrue(model.options.screenText)
            model.setScreenText(false, settings: settings)
            XCTAssertFalse(model.options.screenText)
        }
    }

    func testTheAnswerIsStoredAtOnceWithoutTouchingAnythingElse() throws {
        let previousStore = AppSettings.credentialStore
        AppSettings.credentialStore = InMemoryCredentialStore()
        defer { AppSettings.credentialStore = previousStore }
        let language = CoreL10n.language
        defer { CoreL10n.setLanguage(language) }

        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        var written: [AppSettings] = []
        model.persistLaunchSettings = { written.append($0) }
        var current = AppSettings()
        current.translationTargetLanguage = "en"
        model.settings = current

        var answer = AppSettings()
        answer.screenTextScreenshotConsentAccepted = true
        answer.translationTargetLanguage = "ja"
        model.storeScreenTextConsent(answer)

        XCTAssertEqual(written.count, 1)
        XCTAssertTrue(model.settings.screenTextScreenshotConsentAccepted)
        XCTAssertEqual(model.settings.translationTargetLanguage, "en", "Only the two answers are taken over")
        XCTAssertEqual(written.first?.translationTargetLanguage, "en")

        // A write that fails leaves the settings as they were.
        struct Refused: Error {}
        model.persistLaunchSettings = { _ in throw Refused() }
        var textOnly = AppSettings()
        textOnly.screenTextJudgement = .textOnly
        model.storeScreenTextConsent(textOnly)
        XCTAssertEqual(model.settings.screenTextJudgement, .textWithScreenshots)
    }

    // MARK: Words

    func testTheWordsAreInAllThreeTables() {
        let language = CoreL10n.language
        defer { CoreL10n.setLanguage(language) }
        let keys = [
            L.ScreenText.optionTitle, L.ScreenText.optionHelp, L.ScreenText.consentTitle, L.ScreenText.consentMessage,
            L.ScreenText.consentAllow, L.ScreenText.consentTextOnly, L.ScreenText.consentCancel,
            L.ScreenText.judgementTitle, L.ScreenText.judgementTextOnly, L.ScreenText.judgementWithScreenshots,
            L.ScreenText.judgementHelp, L.ScreenText.judgementConfirmTitle, L.ScreenText.judgementConfirmAction,
            L.ScreenText.statusWaiting, L.ScreenText.statusPreparing, L.ScreenText.statusRecognising,
            L.ScreenText.statusSelecting, L.ScreenText.noteNotFinished, L.ScreenText.noteResumeSkipped,
            L.ScreenText.noteImagesUnsupported, L.ScreenText.reasonServiceUnsupported, L.ScreenText.reasonNoVideo,
            L.ScreenText.cannotReadFrames,
        ]
        for code in ResolvedLanguage.allCases {
            CoreL10n.setLanguage(code)
            for key in keys {
                let text = CoreL10n.t(key)
                XCTAssertFalse(text.isEmpty || text == key, "\(key) in \(code)")
            }
        }

        CoreL10n.setLanguage(.zhHans)
        XCTAssertEqual(CoreL10n.t(L.ScreenText.optionTitle), "画面翻译")
        XCTAssertEqual(
            CoreL10n.t(L.ScreenText.consentMessage),
            "画面截图会上传到你的翻译服务，画面里的聊天记录等内容也会被发送。"
        )
        // The same question and button as in Settings.
        XCTAssertEqual(CoreL10n.t(L.ScreenText.consentTitle), CoreL10n.t(L.ScreenText.judgementConfirmTitle))
        XCTAssertEqual(CoreL10n.t(L.ScreenText.consentAllow), "允许上传截图")
        XCTAssertEqual(CoreL10n.t(L.ScreenText.consentAllow), CoreL10n.t(L.ScreenText.judgementConfirmAction))
        XCTAssertEqual(CoreL10n.t(L.ScreenText.consentTextOnly), "只发文字")
        XCTAssertEqual(CoreL10n.t(L.ScreenText.consentCancel), "取消")
        XCTAssertEqual(CoreL10n.t(L.ScreenText.noteNotFinished, "原因"), "画面翻译没完成：原因")
        XCTAssertEqual(CoreL10n.t(L.ScreenText.noteResumeSkipped), "画面翻译没做完，重试可补做")
        XCTAssertEqual(CoreL10n.t(L.ScreenText.noteImagesUnsupported), "这个模型看不了图片，已改为只发文字")
        XCTAssertEqual(CoreL10n.t(L.ScreenText.statusPreparing), "准备画面翻译…")
    }
}
