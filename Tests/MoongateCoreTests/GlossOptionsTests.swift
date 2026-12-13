import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// 名词注释 as an option: off by default, remembered by the add popover, carried to the
/// task's own settings, and only for a service that can look things up.
@MainActor
final class GlossOptionsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "GlossOptionsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    /// DeepSeek's own endpoint on the OpenAI-compatible engine.
    private func deepSeekSettings() -> AppSettings {
        var settings = AppSettings()
        settings.translationFollowsDefault = false
        settings.translationEngine = .openAICompatible
        settings.translationBaseURL = "https://api.deepseek.com"
        return settings
    }

    private func otherServiceSettings() -> AppSettings {
        var settings = deepSeekSettings()
        settings.translationBaseURL = "https://llm.example.com"
        return settings
    }

    // MARK: Settings

    func testTheKeyIsOffNotWrittenUntilSetAndReadLeniently() throws {
        XCTAssertFalse(AppSettings().glossesEnabled)
        let untouched = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as? [String: Any]
        )
        XCTAssertNil(untouched["glossesEnabled"], "A settings file that never used it is written as before")

        var settings = AppSettings()
        settings.glossesEnabled = true
        let data = try JSONEncoder().encode(settings)
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(written["glossesEnabled"] as? Bool, true)
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: data).glossesEnabled)

        var object = untouched
        object["glossesEnabled"] = "yes"
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(decoded.glossesEnabled, "A value this build cannot read does not void the whole file")
    }

    // MARK: From the popover to the task

    func testTheToggleIsOffUntilSwitchedOnAndThenRemembered() {
        let settings = deepSeekSettings()
        XCTAssertFalse(AddOptions.load(from: defaults, settings: settings).glosses)

        var options = AddOptions(targetLanguage: "zh-Hans", resolution: .best)
        XCTAssertFalse(options.glosses)
        options.glosses = true
        options.save(to: defaults)
        XCTAssertTrue(defaults.bool(forKey: "add.glosses"))
        XCTAssertFalse(defaults.bool(forKey: "add.screenText"), "The two switches are remembered apart")
        let loaded = AddOptions.load(from: defaults, settings: settings)
        XCTAssertTrue(loaded.glosses)
        XCTAssertFalse(loaded.screenText)
    }

    func testTheToggleIsOnlyOfferedWithATranslationLanguage() {
        XCTAssertTrue(AddOptions(targetLanguage: "en", resolution: .best).offersGlosses)
        XCTAssertFalse(AddOptions(targetLanguage: nil, resolution: .best).offersGlosses)
    }

    func testTheOptionReachesTheTasksOwnSettingsOnlyWhenItTranslates() throws {
        let settings = deepSeekSettings()
        var options = AddOptions(targetLanguage: "zh-Hans", resolution: .best)
        options.glosses = true

        for choice in [AddChoice.subtitleFile, .burnIn] {
            let configuration = try XCTUnwrap(options.configuration(for: choice, settings: settings))
            XCTAssertTrue(configuration.glosses, "\(choice)")
            XCTAssertFalse(configuration.screenText, "\(choice): either can be on alone")
            let task = configuration.applying(to: settings)
            XCTAssertTrue(task.glossesEnabled, "\(choice)")
            XCTAssertFalse(task.screenTextEnabled, "\(choice)")
        }
        let videoOnly = try XCTUnwrap(options.configuration(for: .videoOnly, settings: settings))
        XCTAssertFalse(videoOnly.glosses)
        XCTAssertFalse(videoOnly.applying(to: settings).glossesEnabled)

        var untranslated = AddOptions(targetLanguage: nil, resolution: .best)
        untranslated.glosses = true
        for choice in AddChoice.allCases {
            let configuration = try XCTUnwrap(untranslated.configuration(for: choice, settings: settings))
            XCTAssertFalse(configuration.glosses, "\(choice)")
            XCTAssertFalse(configuration.applying(to: settings).glossesEnabled, "\(choice)")
        }

        options.glosses = false
        let off = try XCTUnwrap(options.configuration(for: .burnIn, settings: settings))
        XCTAssertFalse(off.applying(to: settings).glossesEnabled)
    }

    func testARememberedSwitchDoesNothingWithAServiceThatCannotSearch() throws {
        var options = AddOptions(targetLanguage: "zh-Hans", resolution: .best)
        options.glosses = true
        options.screenText = true
        let settings = otherServiceSettings()
        XCTAssertEqual(GlossAvailability.of(settings), .unavailable(.needsDeepSeekOfficial))

        let configuration = try XCTUnwrap(options.configuration(for: .burnIn, settings: settings))
        XCTAssertFalse(configuration.glosses, "The toggle shows as off and disabled; the task matches it")
        XCTAssertFalse(configuration.applying(to: settings).glossesEnabled)
        XCTAssertTrue(configuration.screenText, "The other switch is not touched")
        XCTAssertTrue(options.glosses, "What the person chose is kept for when the service can")
    }

    func testTheDraftDropsItForAnOutcomeWithoutTranslation() {
        var draft = DownloadOptionsDraft.defaults(from: AppSettings())
        XCTAssertFalse(draft.glosses)
        draft.glosses = true
        draft.subtitleOutcome = .none
        XCTAssertFalse(draft.queuedConfiguration().glosses)
        draft.subtitleOutcome = .original
        XCTAssertFalse(draft.queuedConfiguration().glosses)
        draft.subtitleOutcome = .translatedFile
        XCTAssertTrue(draft.queuedConfiguration().glosses)
        XCTAssertTrue(DownloadOptionsDraft(configuration: draft.queuedConfiguration()).glosses)
    }

    func testAConfigurationNeverSwitchesItOnForAModeThatDoesNotTranslate() {
        var global = AppSettings()
        // Whatever the global settings say, the task follows its own configuration.
        global.glossesEnabled = true
        XCTAssertFalse(QueuedProcessingConfiguration(subtitleMode: .burnIn).applying(to: global).glossesEnabled)
        XCTAssertFalse(
            QueuedProcessingConfiguration(subtitleMode: .off, glosses: true).applying(to: global).glossesEnabled
        )
        XCTAssertFalse(
            QueuedProcessingConfiguration(subtitleMode: .burnOriginal, glosses: true).applying(to: global).glossesEnabled
        )
        XCTAssertTrue(
            QueuedProcessingConfiguration(subtitleMode: .srtOnly, glosses: true).applying(to: AppSettings()).glossesEnabled
        )
    }

    func testRefreshingTheServiceKeepsWhetherTheTaskHasGlosses() {
        var task = AppSettings()
        task.glossesEnabled = true
        var current = AppSettings()
        current.glossesEnabled = false
        XCTAssertTrue(QueuedProcessingConfiguration.refreshingServiceSettings(of: task, from: current).glossesEnabled)

        task.glossesEnabled = false
        current.glossesEnabled = true
        XCTAssertFalse(QueuedProcessingConfiguration.refreshingServiceSettings(of: task, from: current).glossesEnabled)
    }

    func testALinkStillBeingAddedKeepsTheOptionAndOldFilesStayOff() throws {
        let on = QueuedProcessingConfiguration(subtitleMode: .burnIn, glosses: true)
        let data = try JSONEncoder().encode(PendingAddStore.Configuration(on))
        XCTAssertEqual(try JSONDecoder().decode(PendingAddStore.Configuration.self, from: data).queued, on)

        let off = QueuedProcessingConfiguration(subtitleMode: .burnIn)
        let offData = try JSONEncoder().encode(PendingAddStore.Configuration(off))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: offData) as? [String: Any])
        XCTAssertNil(object["glosses"], "A file that never used it is written as before")
        XCTAssertEqual(try JSONDecoder().decode(PendingAddStore.Configuration.self, from: offData).queued, off)
    }

    // MARK: Words

    func testTheWordsAreInAllThreeTables() {
        let language = CoreL10n.language
        defer { CoreL10n.setLanguage(language) }
        let keys = [
            L.Glosses.optionTitle, L.Glosses.optionHelp, L.Glosses.unavailableReason, L.Glosses.statusPicking,
            L.Glosses.statusVerifying, L.Glosses.noteNotFinished, L.Glosses.noteResumeSkipped,
            L.Glosses.reasonNoSubtitleDocument,
        ]
        for code in ResolvedLanguage.allCases {
            CoreL10n.setLanguage(code)
            for key in keys {
                let text = CoreL10n.t(key)
                XCTAssertFalse(text.isEmpty || text == key, "\(key) in \(code)")
            }
        }

        CoreL10n.setLanguage(.zhHans)
        XCTAssertEqual(CoreL10n.t(L.Glosses.optionTitle), "名词注释")
        XCTAssertEqual(CoreL10n.t(L.Glosses.unavailableReason), "名词注释需要 DeepSeek 官方服务")
        XCTAssertEqual(GlossAvailability.of(otherServiceSettings()).reasonText, "名词注释需要 DeepSeek 官方服务")
        XCTAssertEqual(CoreL10n.t(L.Glosses.noteNotFinished, "HTTP 500"), "名词注释没完成：HTTP 500")
        XCTAssertEqual(CoreL10n.t(L.Glosses.optionTitle), CoreL10n.t(L.Subtitles.glossLayer), "One name for the feature")
    }
}
