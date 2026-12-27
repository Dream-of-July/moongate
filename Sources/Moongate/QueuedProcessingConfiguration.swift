import Foundation
import MoongateCore

/// The editable configuration attached to a task before it enters the queue
/// pipeline. It deliberately contains no credentials; task-only model and
/// language overrides are applied to an in-memory AppSettings snapshot only
/// when the task is created or updated.
struct QueuedProcessingConfiguration: Equatable, Sendable {
    var quality: String
    var outputFormat: OutputFormat
    var subtitleMode: ChineseSubtitleMode
    var subtitleSourcePolicy: SubtitleSourcePolicy
    var targetLanguage: String
    var transcriptionModel: String?
    var translationModel: String?
    var subtitleStyle: SubtitleStyle
    /// With `subtitleMode == .off`: still pick a subtitle source (platform
    /// subtitles or recognition) and keep that subtitle as the result, the
    /// "subtitle file, no translation" choice. The pipeline already does this
    /// for an off-mode task that has a subtitle track; only the new-download
    /// path needs to be told to choose one. Never persisted.
    var keepsSourceSubtitle: Bool
    /// 画面翻译: also translate the important text in the picture. Only a task
    /// that translates its subtitles does it; see `applying(to:)`.
    var screenText: Bool
    /// 名词注释: also explain the names a viewer probably does not know. Like
    /// `screenText`, only a task that translates its subtitles does it.
    var glosses: Bool

    init(
        quality: String = "best",
        outputFormat: OutputFormat = .original,
        subtitleMode: ChineseSubtitleMode = .off,
        subtitleSourcePolicy: SubtitleSourcePolicy = .autoBest,
        targetLanguage: String = "zh-Hans",
        transcriptionModel: String? = nil,
        translationModel: String? = nil,
        subtitleStyle: SubtitleStyle = .bilingual,
        keepsSourceSubtitle: Bool = false,
        screenText: Bool = false,
        glosses: Bool = false
    ) {
        self.quality = quality
        self.outputFormat = outputFormat
        self.subtitleMode = subtitleMode
        self.subtitleSourcePolicy = subtitleSourcePolicy
        self.targetLanguage = targetLanguage
        self.transcriptionModel = Self.nonEmpty(transcriptionModel)
        self.translationModel = Self.nonEmpty(translationModel)
        self.subtitleStyle = subtitleStyle
        self.keepsSourceSubtitle = keepsSourceSubtitle
        self.screenText = screenText
        self.glosses = glosses
    }

    /// The task should come out with a subtitle file, translated or not.
    var picksSubtitleSource: Bool { subtitleMode != .off || keepsSourceSubtitle }

    static func defaults(from settings: AppSettings) -> Self {
        let subtitleMode = settings.lastSubtitleMode
            .flatMap(ChineseSubtitleMode.init(rawValue:)) ?? .off
        let sourcePolicy: SubtitleSourcePolicy
        switch settings.subtitleRecognitionMode {
        case .alwaysLocal:
            sourcePolicy = .forceLocalASR
        case .platformOnly:
            sourcePolicy = .forcePlatform
        case .automatic:
            sourcePolicy = .autoBest
        }
        let translationModel = settings.translationFollowsDefault
            ? settings.aiModel : settings.translationModel
        return Self(
            quality: settings.defaultDownloadResolution.identifier(
                preferring: settings.defaultDownloadFormat.preferredCodecs
            ),
            outputFormat: settings.defaultDownloadFormat.outputFormat,
            subtitleMode: subtitleMode,
            subtitleSourcePolicy: sourcePolicy,
            targetLanguage: settings.translationTargetLanguage,
            transcriptionModel: settings.localASRModelID,
            translationModel: translationModel,
            subtitleStyle: settings.subtitleStyle
        )
    }

    func applying(
        to settings: AppSettings,
        modelManifest: ASRModelManifest = .recommendedWhisperCpp,
        modelStore: ASRModelStore? = nil
    ) -> AppSettings {
        var snapshot = settings
        snapshot.translationTargetLanguage = targetLanguage
        // The task's own choice, never the global settings': without translated
        // subtitles there is nothing to put the on-screen translation beside.
        snapshot.screenTextEnabled = screenText && subtitleMode.requiresTranslation
        snapshot.glossesEnabled = glosses && subtitleMode.requiresTranslation
        snapshot.subtitleStyle = subtitleStyle
        if let transcriptionModel {
            snapshot.localASRModelID = transcriptionModel
            // A model ID is not enough to switch the recognizer. Reusing the
            // previous model path would make the UI claim one model while
            // whisper actually runs another. Keep a same-ID custom setup,
            // otherwise resolve only a verified managed model; a missing or
            // unknown selection is deliberately left pathless so start can
            // report a recoverable readiness issue instead of lying.
            if transcriptionModel != settings.localASRModelID {
                snapshot.localASRModelPath = Self.managedModelPath(
                    id: transcriptionModel,
                    manifest: modelManifest,
                    store: modelStore
                ) ?? ""
            }
        }
        if let translationModel {
            // Pin the task to the service it would have used anyway; only the
            // model name is the task's own choice. Copying the effective
            // endpoint first keeps a "follow default" setup from silently
            // switching to the (possibly stale) separate translation slot.
            snapshot = snapshot.applyingTranslationConfig(snapshot.effectiveTranslationConfig)
            snapshot.translationModel = translationModel
            snapshot.translationFollowsDefault = false
        }
        return snapshot
    }

    /// Brings a task's frozen settings snapshot up to date with the person's
    /// current translation / AI service setup before the task runs again.
    ///
    /// A queue item freezes a full `AppSettings` copy when it is created. If
    /// translation was not set up then, finishing the setup later must reach
    /// the retried task, otherwise it keeps failing with the old, incomplete
    /// service. The refreshed fields are the global service configuration:
    /// engine/provider, service addresses, model names, credentials, whether
    /// translation and summary follow the default AI setup, and AI translation
    /// planning. Everything the person chose for this task stays as it was:
    /// subtitle mode, target language, style, quality/format and recognition.
    ///
    /// The task's translation model survives only when the task's own
    /// service setup was complete (so the task was not waiting for setup) and
    /// the current setup still points at the same service (engine and
    /// address). When the task froze an incomplete setup, the setup the person
    /// finished since then is taken as a whole, model included; a model picked
    /// for a service that is no longer configured would just fail again.
    static func refreshingServiceSettings(
        of task: AppSettings,
        from current: AppSettings
    ) -> AppSettings {
        var refreshed = task

        refreshed.translationProvider = current.translationProvider
        refreshed.translationEngine = current.translationEngine
        refreshed.localSubtitleSelection = current.localSubtitleSelection
        refreshed.translationBaseURL = current.translationBaseURL
        refreshed.translationModel = current.translationModel
        refreshed.translationAuthToken = current.translationAuthToken
        refreshed.translationFollowsDefault = current.translationFollowsDefault

        refreshed.aiEngine = current.aiEngine
        refreshed.aiBaseURL = current.aiBaseURL
        refreshed.aiModel = current.aiModel
        refreshed.aiAuthToken = current.aiAuthToken

        refreshed.summaryFollowsDefault = current.summaryFollowsDefault
        refreshed.summaryEngine = current.summaryEngine
        refreshed.summaryBaseURL = current.summaryBaseURL
        refreshed.summaryModel = current.summaryModel
        refreshed.summaryAuthToken = current.summaryAuthToken

        refreshed.smartTranslationPromptsEnabled = current.smartTranslationPromptsEnabled

        // A credential always travels with the service it belongs to: refresh
        // the cloud recognition endpoint, model and token together so a new key
        // is never sent to the endpoint the task was frozen with. Whether the
        // task uses cloud recognition at all (enabled / consent) stays its own.
        refreshed.cloudASRBaseURL = current.cloudASRBaseURL
        refreshed.cloudASRModel = current.cloudASRModel
        refreshed.cloudASRAuthToken = current.cloudASRAuthToken

        // Whether screenshots may be uploaded is the person's current answer, never
        // the one frozen with the task: switching to text only (or a consent that is
        // no longer there) has to reach every task that has not run yet. Whether the
        // task translates on-screen text at all stays its own.
        refreshed.screenTextJudgement = current.screenTextJudgement
        refreshed.screenTextScreenshotConsentAccepted = current.screenTextScreenshotConsentAccepted

        // Looking up public lyrics sends the title and channel name to LRCLIB. Turning it
        // off reaches retries and resumed tasks too, including records from builds that
        // had no such setting (they read as on). A task's own "off" stays off.
        if !current.lyricsReferenceEnabled { refreshed.lyricsReferenceEnabled = false }

        let previous = task.effectiveTranslationConfig
        let now = current.effectiveTranslationConfig
        if previous.isCloudConfigurationComplete,
           let taskModel = nonEmpty(previous.model),
           previous.engine == now.engine,
           sameAddress(previous.baseURL, now.baseURL),
           taskModel != now.model.trimmingCharacters(in: .whitespacesAndNewlines) {
            refreshed = refreshed.applyingTranslationConfig(now)
            refreshed.translationModel = taskModel
            refreshed.translationFollowsDefault = false
        }
        return refreshed
    }

    private static func sameAddress(_ lhs: String, _ rhs: String) -> Bool {
        func normalized(_ value: String) -> String {
            var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while trimmed.hasSuffix("/") { trimmed.removeLast() }
            return trimmed
        }
        return normalized(lhs) == normalized(rhs)
    }

    var libraryConfiguration: LibraryProcessingConfiguration {
        LibraryProcessingConfiguration(
            outputFormat: outputFormat.rawValue,
            subtitleMode: subtitleMode.rawValue,
            subtitleSource: librarySubtitleSource?.rawValue,
            transcriptionModel: transcriptionModel,
            translationModel: translationModel,
            targetLanguage: targetLanguage,
            subtitleStyle: subtitleStyle.rawValue,
            quality: quality
        )
    }

    private var librarySubtitleSource: SubtitleSourceKind? {
        switch subtitleSourcePolicy {
        case .forceLocalASR, .preferLocalASR, .compareLocalASR:
            .localASR
        case .cloudASR:
            .cloudASR
        case .importedFile:
            .importedFile
        case .forcePlatform, .preferPlatform:
            .platformAuto
        case .autoBest:
            nil
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// The recognition model a reprocess asks for. `chosen` is the model in the options
    /// the person confirmed, `recorded` the one the earlier version names. A model the
    /// person picked stays as it is: an unknown or missing pick is left pathless, so the
    /// task waits with a message instead of running another model. A recorded value the
    /// person did not touch that this Mac cannot run (a deleted model, the old "Whisper"
    /// placeholder, a cloud model's name) becomes nil: the task takes the current model.
    static func reprocessTranscriptionModel(
        chosen: String?,
        recorded: String?,
        settings: AppSettings,
        manifest: ASRModelManifest = .recommendedWhisperCpp,
        store: ASRModelStore? = nil
    ) -> String? {
        guard let chosen = nonEmpty(chosen) else { return nil }
        guard chosen == nonEmpty(recorded) else { return chosen }
        return canRun(modelID: chosen, settings: settings, manifest: manifest, store: store) ? chosen : nil
    }

    /// Whether a task asking for this model would find a file to run: the model the
    /// settings already point at, or an installed, verified managed model.
    static func canRun(
        modelID: String,
        settings: AppSettings,
        manifest: ASRModelManifest = .recommendedWhisperCpp,
        store: ASRModelStore? = nil
    ) -> Bool {
        if modelID == settings.localASRModelID,
           !settings.localASRModelPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return managedModelPath(id: modelID, manifest: manifest, store: store) != nil
    }

    static func managedModelPath(
        id: String,
        manifest: ASRModelManifest,
        store: ASRModelStore?
    ) -> String? {
        let directory = store?.directoryURL ?? RecognitionModelPresentation.appModelsDirectory
        guard let model = manifest.models.first(where: { $0.id == id }) else {
            // An added model: found through the list in the models folder.
            guard CustomASRModelID.isCustom(id) else { return nil }
            return ASRModelLibrary.withAddedModels(directoryURL: directory, builtIn: ASRModelManifest(models: []))
                .installedPath(id: id)
        }
        let resolvedStore = store ?? ASRModelStore(directoryURL: directory)
        guard let status = try? resolvedStore.status(for: model), status.isInstalled else {
            return nil
        }
        return status.installedURL.path
    }
}

/// A link plus its editable pre-run configuration. It becomes a stable queue
/// record only after source resolution/analyse succeeds.
struct DownloadDraft: Identifiable, Equatable, Sendable {
    let id: UUID
    let sourceURL: String
    var configuration: QueuedProcessingConfiguration

    init(id: UUID = UUID(), sourceURL: String, configuration: QueuedProcessingConfiguration) {
        self.id = id
        self.sourceURL = sourceURL
        self.configuration = configuration
    }
}

// `ProcessingSnapshot` lives in MoongateCore (Pipeline/ProcessingSnapshot.swift).
