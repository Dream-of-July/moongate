import XCTest
@testable import Moongate
@testable import MoongateCore

final class QueuedProcessingConfigurationTests: XCTestCase {
    /// The subtitle-recognition setting picks every new task's source policy.
    func testDefaultsMapSubtitleRecognitionModeToSourcePolicy() {
        let expected: [(SubtitleRecognitionMode, SubtitleSourcePolicy)] = [
            (.automatic, .autoBest),
            (.alwaysLocal, .forceLocalASR),
            (.platformOnly, .forcePlatform),
        ]
        for (mode, policy) in expected {
            var settings = AppSettings()
            settings.subtitleRecognitionMode = mode
            XCTAssertEqual(QueuedProcessingConfiguration.defaults(from: settings).subtitleSourcePolicy, policy, "\(mode)")
        }
    }

    func testExplicitDraftOverridesApplyOnlyToItsTaskSettings() {
        var defaults = AppSettings()
        defaults.translationModel = "default-translation"
        defaults.translationFollowsDefault = true
        defaults.aiModel = "default-ai"
        defaults.translationTargetLanguage = "zh-Hans"
        defaults.localASRModelID = "base"
        defaults.subtitleStyle = .bilingual
        defaults.lastSubtitleMode = ChineseSubtitleMode.off.rawValue
        defaults.lastOutputFormat = .original
        let configuration = QueuedProcessingConfiguration(
            quality: "bv*[height<=720]+ba/b[height<=720]",
            outputFormat: .mp4H264,
            subtitleMode: .burnIn,
            subtitleSourcePolicy: .forceLocalASR,
            targetLanguage: "en",
            transcriptionModel: "large-v3",
            translationModel: "task-translation",
            subtitleStyle: .chineseOnly
        )

        let applied = configuration.applying(to: defaults)

        XCTAssertEqual(applied.translationTargetLanguage, "en")
        XCTAssertEqual(applied.localASRModelID, "large-v3")
        XCTAssertEqual(applied.translationModel, "task-translation")
        XCTAssertFalse(applied.translationFollowsDefault)
        XCTAssertEqual(applied.subtitleStyle, .chineseOnly)
        XCTAssertEqual(defaults.translationTargetLanguage, "zh-Hans")
        XCTAssertEqual(defaults.localASRModelID, "base")
        XCTAssertTrue(defaults.translationFollowsDefault)
    }

    func testChangingToAnUnknownLocalModelNeverReusesThePreviousModelFile() {
        var defaults = AppSettings()
        defaults.localASRModelID = "custom:current"
        defaults.localASRModelPath = "/private/models/current.bin"
        let configuration = QueuedProcessingConfiguration(
            subtitleSourcePolicy: .forceLocalASR,
            transcriptionModel: "whisper.cpp:not-installed"
        )

        let applied = configuration.applying(to: defaults)

        XCTAssertEqual(applied.localASRModelID, "whisper.cpp:not-installed")
        XCTAssertEqual(applied.localASRModelPath, "")
        XCTAssertEqual(defaults.localASRModelPath, "/private/models/current.bin")
    }

    func testKeepingTheCurrentCustomLocalModelPreservesItsConfiguredFile() {
        var defaults = AppSettings()
        defaults.localASRModelID = "custom:current"
        defaults.localASRModelPath = "/private/models/current.bin"
        let configuration = QueuedProcessingConfiguration(
            subtitleSourcePolicy: .forceLocalASR,
            transcriptionModel: "custom:current"
        )

        let applied = configuration.applying(to: defaults)

        XCTAssertEqual(applied.localASRModelID, "custom:current")
        XCTAssertEqual(applied.localASRModelPath, "/private/models/current.bin")
    }

    /// Reprocess: a recorded model the person left alone that cannot run here becomes
    /// "the current model"; a model the person picked is kept, installed or not.
    func testReprocessFallsBackToTheCurrentModelOnlyForAnUntouchedModelThatCannotRun() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory
            .appendingPathComponent("reprocess-model-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: directory) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("source.bin")
        try Data("installed".utf8).write(to: source)
        let sha = try ASRModelStore.sha256(of: source)
        try fm.removeItem(at: source)
        func model(_ id: String, _ file: String, _ sha: String) throws -> ASRModelInfo {
            try ASRModelInfo(
                id: id, displayName: id, fileName: file,
                downloadURL: XCTUnwrap(URL(string: "https://huggingface.co/x/y/resolve/main/\(file)")),
                sizeBytes: 9, sha256: sha, memoryRequiredMB: 64, license: "MIT", sourceDescription: "fixture"
            )
        }
        let installed = try model("whisper.cpp:installed", "ggml-installed.bin", sha)
        let deleted = try model("whisper.cpp:deleted", "ggml-deleted.bin", String(repeating: "b", count: 64))
        let manifest = ASRModelManifest(models: [installed, deleted])
        let store = ASRModelStore(directoryURL: directory, availableCapacityProvider: { _ in 1 << 20 })
        try Data("installed".utf8).write(to: store.installedURL(for: installed))
        var settings = AppSettings()
        settings.localASRModelID = "whisper.cpp:current"
        settings.localASRModelPath = "/models/current.bin"

        func resolve(chosen: String?, recorded: String?) -> String? {
            QueuedProcessingConfiguration.reprocessTranscriptionModel(
                chosen: chosen, recorded: recorded, settings: settings, manifest: manifest, store: store
            )
        }
        // Untouched and runnable: kept.
        XCTAssertEqual(resolve(chosen: installed.id, recorded: installed.id), installed.id)
        XCTAssertEqual(resolve(chosen: "whisper.cpp:current", recorded: "whisper.cpp:current"), "whisper.cpp:current")
        // Untouched and not runnable here: the current model.
        for recorded in [deleted.id, "Whisper", "whisper-1", "sidecar:local-precise", "whisper.cpp:a → whisper-1"] {
            XCTAssertNil(resolve(chosen: recorded, recorded: recorded), recorded)
        }
        // Picked by the person: as it is, so a missing pick waits instead of running another model.
        XCTAssertEqual(resolve(chosen: deleted.id, recorded: installed.id), deleted.id)
        XCTAssertEqual(resolve(chosen: installed.id, recorded: "whisper-1"), installed.id)
        XCTAssertNil(resolve(chosen: nil, recorded: installed.id))
        XCTAssertNil(resolve(chosen: "  ", recorded: nil))
    }

    func testDefaultsAndLibraryProjectionRetainTheQueuedConfiguration() {
        var settings = AppSettings()
        settings.translationModel = "translator"
        settings.translationFollowsDefault = false
        settings.translationTargetLanguage = "zh-Hant"
        settings.localASRModelID = "small"
        settings.subtitleStyle = .bilingual
        settings.lastSubtitleMode = ChineseSubtitleMode.srtOnly.rawValue
        settings.lastOutputFormat = .mkv

        let configuration = QueuedProcessingConfiguration.defaults(from: settings)

        XCTAssertEqual(configuration.outputFormat, .mkv)
        XCTAssertEqual(configuration.subtitleMode, .srtOnly)
        XCTAssertEqual(configuration.targetLanguage, "zh-Hant")
        XCTAssertEqual(configuration.translationModel, "translator")
        XCTAssertEqual(configuration.libraryConfiguration.outputFormat, OutputFormat.mkv.rawValue)
        XCTAssertEqual(configuration.libraryConfiguration.subtitleMode, ChineseSubtitleMode.srtOnly.rawValue)
        XCTAssertEqual(configuration.libraryConfiguration.subtitleStyle, SubtitleStyle.bilingual.rawValue)

        let draft = DownloadDraft(sourceURL: "https://example.com/video", configuration: configuration)
        XCTAssertEqual(draft.sourceURL, "https://example.com/video")
        XCTAssertEqual(draft.configuration, configuration)
    }

    // MARK: Retry refresh of the service setup

    func testRetryRefreshTakesTheTranslationSetupFinishedAfterTheTaskWasFrozen() {
        var frozen = AppSettings()
        frozen.aiEngine = .anthropicCompatible
        frozen.aiBaseURL = TranslationProvider.anthropic.defaultBaseURL
        frozen.aiModel = ""
        frozen.aiAuthToken = ""
        frozen.translationFollowsDefault = true
        frozen.translationTargetLanguage = "ja"
        frozen.subtitleStyle = .chineseOnly
        frozen.localASRModelID = "large-v3"
        frozen.subtitleRecognitionMode = .alwaysLocal
        frozen.lastOutputFormat = .mkv

        var current = AppSettings()
        current.aiEngine = .openAICompatible
        current.aiBaseURL = "https://gateway.example.com"
        current.aiModel = "gpt-current"
        current.aiAuthToken = "current-token"
        current.translationFollowsDefault = true
        current.smartTranslationPromptsEnabled = true
        current.translationTargetLanguage = "zh-Hans"
        current.subtitleStyle = .bilingual
        current.localASRModelID = "base"
        current.subtitleRecognitionMode = .automatic

        let refreshed = QueuedProcessingConfiguration.refreshingServiceSettings(of: frozen, from: current)

        let config = refreshed.effectiveTranslationConfig
        XCTAssertEqual(config.engine, .openAICompatible)
        XCTAssertEqual(config.baseURL, "https://gateway.example.com")
        XCTAssertEqual(config.model, "gpt-current")
        XCTAssertEqual(config.authToken, "current-token")
        XCTAssertTrue(refreshed.isTranslationConfigured)
        XCTAssertTrue(refreshed.smartTranslationPromptsEnabled)
        // The task's own choices stay with the task.
        XCTAssertEqual(refreshed.translationTargetLanguage, "ja")
        XCTAssertEqual(refreshed.subtitleStyle, .chineseOnly)
        XCTAssertEqual(refreshed.localASRModelID, "large-v3")
        XCTAssertEqual(refreshed.subtitleRecognitionMode, .alwaysLocal)
        XCTAssertEqual(refreshed.lastOutputFormat, .mkv)
    }

    func testRetryRefreshUsesTheSeparateTranslationServiceWhenItNoLongerFollowsTheDefault() {
        var frozen = AppSettings()
        frozen.translationFollowsDefault = true
        frozen.aiModel = ""

        var current = AppSettings()
        current.translationFollowsDefault = false
        current.setTranslationProvider(.openai)
        current.translationModel = "gpt-translate"
        current.translationAuthToken = "translate-token"
        current.summaryFollowsDefault = false
        current.summaryModel = "summary-model"
        current.summaryAuthToken = "summary-token"

        let refreshed = QueuedProcessingConfiguration.refreshingServiceSettings(of: frozen, from: current)

        XCTAssertFalse(refreshed.translationFollowsDefault)
        XCTAssertEqual(refreshed.effectiveTranslationConfig, current.effectiveTranslationConfig)
        XCTAssertEqual(refreshed.effectiveSummaryConfig, current.effectiveSummaryConfig)
    }

    func testRetryRefreshKeepsATaskModelForTheSameCompleteServiceAndUpdatesCredentials() {
        var current = AppSettings()
        current.aiEngine = .anthropicCompatible
        current.aiBaseURL = "https://api.anthropic.com/"
        current.aiModel = "default-model"
        current.aiAuthToken = "rotated-token"
        current.translationFollowsDefault = true
        current.cloudASRAuthToken = "rotated-cloud-token"

        var global = current
        global.aiAuthToken = "old-token"
        global.aiBaseURL = "https://api.anthropic.com"
        global.cloudASRAuthToken = "old-cloud-token"
        let frozen = QueuedProcessingConfiguration(translationModel: "task-model").applying(to: global)

        let refreshed = QueuedProcessingConfiguration.refreshingServiceSettings(of: frozen, from: current)

        let config = refreshed.effectiveTranslationConfig
        XCTAssertEqual(config.engine, .anthropicCompatible)
        XCTAssertEqual(config.model, "task-model")
        XCTAssertEqual(config.authToken, "rotated-token")
        XCTAssertEqual(refreshed.cloudASRAuthToken, "rotated-cloud-token")
        // Summary keeps following the current default setup.
        XCTAssertEqual(refreshed.effectiveSummaryConfig.model, "default-model")
    }

    func testRetryRefreshKeepsTheCloudRecognitionKeyPairedWithItsEndpoint() {
        var frozen = AppSettings()
        frozen.cloudASREnabled = true
        frozen.cloudASRConsentAccepted = true
        frozen.cloudASRBaseURL = "https://old-service.example"
        frozen.cloudASRModel = "old-model"
        frozen.cloudASRAuthToken = "old-key"

        var current = AppSettings()
        current.cloudASREnabled = false
        current.cloudASRConsentAccepted = false
        current.cloudASRBaseURL = "https://new-service.example"
        current.cloudASRModel = "new-model"
        current.cloudASRAuthToken = "new-key"

        let refreshed = QueuedProcessingConfiguration.refreshingServiceSettings(of: frozen, from: current)

        // The new key is only ever paired with the new endpoint.
        XCTAssertEqual(refreshed.cloudASRBaseURL, "https://new-service.example")
        XCTAssertEqual(refreshed.cloudASRModel, "new-model")
        XCTAssertEqual(refreshed.cloudASRAuthToken, "new-key")
        // Whether this task uses cloud recognition stays the task's choice.
        XCTAssertTrue(refreshed.cloudASREnabled)
        XCTAssertTrue(refreshed.cloudASRConsentAccepted)
    }

    func testRetryRefreshDropsATaskModelThatBelongsToAServiceNoLongerConfigured() {
        var global = AppSettings()
        global.aiEngine = .anthropicCompatible
        global.aiBaseURL = TranslationProvider.anthropic.defaultBaseURL
        global.aiModel = "claude-model"
        global.aiAuthToken = "token"
        global.translationFollowsDefault = true
        let frozen = QueuedProcessingConfiguration(translationModel: "task-claude-model").applying(to: global)

        var current = global
        current.aiEngine = .openAICompatible
        current.aiBaseURL = TranslationProvider.openai.defaultBaseURL
        current.aiModel = "gpt-model"

        let refreshed = QueuedProcessingConfiguration.refreshingServiceSettings(of: frozen, from: current)

        XCTAssertEqual(refreshed.effectiveTranslationConfig, current.effectiveTranslationConfig)
    }

    func testRetryRefreshReplacesTheModelOfAnIncompleteFrozenSetup() {
        var global = AppSettings()
        global.aiEngine = .anthropicCompatible
        global.aiBaseURL = TranslationProvider.anthropic.defaultBaseURL
        global.aiModel = "stale-model"
        global.aiAuthToken = ""
        global.translationFollowsDefault = true
        let frozen = QueuedProcessingConfiguration(translationModel: "stale-model").applying(to: global)
        XCTAssertFalse(frozen.isTranslationConfigured)

        var current = global
        current.aiModel = "chosen-during-setup"
        current.aiAuthToken = "new-token"

        let refreshed = QueuedProcessingConfiguration.refreshingServiceSettings(of: frozen, from: current)

        XCTAssertEqual(refreshed.effectiveTranslationConfig, current.effectiveTranslationConfig)
        XCTAssertTrue(refreshed.isTranslationConfigured)
    }

    func testRetryRefreshTurnsTheLyricsLookupOffWhenTheSettingIsNowOff() throws {
        // A record from a build without the setting reads as on.
        let oldRecordSettings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"subtitleStyle":"bilingual"}"#.utf8))
        XCTAssertTrue(oldRecordSettings.lyricsReferenceEnabled)

        var currentOff = AppSettings()
        currentOff.lyricsReferenceEnabled = false
        XCTAssertFalse(QueuedProcessingConfiguration.refreshingServiceSettings(
            of: oldRecordSettings, from: currentOff
        ).lyricsReferenceEnabled)

        // Current on never switches a task's own "off" back on.
        var taskOff = AppSettings()
        taskOff.lyricsReferenceEnabled = false
        XCTAssertFalse(QueuedProcessingConfiguration.refreshingServiceSettings(
            of: taskOff, from: AppSettings()
        ).lyricsReferenceEnabled)
        XCTAssertTrue(QueuedProcessingConfiguration.refreshingServiceSettings(
            of: AppSettings(), from: AppSettings()
        ).lyricsReferenceEnabled)
    }

    func testTaskTranslationModelKeepsTheServiceTheDefaultSetupUses() {
        var settings = AppSettings()
        settings.aiEngine = .openAICompatible
        settings.aiBaseURL = "https://gateway.example.com"
        settings.aiAuthToken = "ai-token"
        settings.translationFollowsDefault = true
        settings.translationEngine = .anthropicCompatible
        settings.translationBaseURL = "https://stale.example.com"
        settings.translationAuthToken = "stale-token"

        let applied = QueuedProcessingConfiguration(translationModel: "task-model").applying(to: settings)

        let config = applied.effectiveTranslationConfig
        XCTAssertEqual(config.engine, .openAICompatible)
        XCTAssertEqual(config.baseURL, "https://gateway.example.com")
        XCTAssertEqual(config.authToken, "ai-token")
        XCTAssertEqual(config.model, "task-model")
    }
}
