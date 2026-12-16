import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 本机识别能不能用（设置的草稿和主窗口的设置共用一套判断）

/// Whether recognition on this Mac can run with these settings. Settings asks with its
/// draft, the main window's setup sheet with the saved settings; both use these.
enum LocalRecognitionReadiness {
    static var modelStoreURL: URL {
        AppSettings.supportDirectory
            .appendingPathComponent("asr", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
    }

    /// The small helper model that finds speech, kept next to the recognition models.
    static var helperStoreURL: URL {
        AppSettings.supportDirectory
            .appendingPathComponent("asr", isDirectory: true)
            .appendingPathComponent("vad", isDirectory: true)
    }

    /// Deletes every recognition model and the helper model (Recognition page, after its
    /// confirmation). Downloaded videos and the cache are elsewhere and untouched.
    static func removeAllRecognitionFiles(fileManager: FileManager = .default) throws {
        for directory in [modelStoreURL, helperStoreURL] where fileManager.fileExists(atPath: directory.path) {
            try fileManager.removeItem(at: directory)
        }
    }

    /// The settings once the files are gone: nothing points at them, recognition is off, and
    /// "always recognise" falls back to automatic.
    static func settingsWithoutRecognitionFiles(_ settings: AppSettings) -> AppSettings {
        var updated = settings
        updated.localASRModelID = ""
        updated.localASRModelPath = ""
        updated.localASRVADModelPath = ""
        updated.localASREnabled = false
        if updated.subtitleRecognitionMode == .alwaysLocal {
            updated.subtitleRecognitionMode = .automatic
        }
        return updated
    }

    static func runtimePath(in settings: AppSettings) -> String? {
        let path = settings.localASRRuntimePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    /// The built-in model the settings point at, with its state. Only its own file is looked
    /// at: the Settings window is built again on each tab switch, keystroke and download
    /// step, and checking the whole list each time kept the main thread busy.
    static func selectedCatalogModel(in settings: AppSettings, storeURL: URL) -> ASRModelCatalogEntry? {
        let selectedID = settings.localASRModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedID.isEmpty,
              let model = ASRModelManifest.recommendedWhisperCpp.models.first(where: { $0.id == selectedID }),
              let status = try? ASRModelStore(directoryURL: storeURL).status(for: model) else {
            return nil
        }
        return ASRModelCatalogEntry(model: model, status: status)
    }

    /// A model file chosen outside the built-in list (an added model, or one picked by hand
    /// in an earlier version).
    static func importedModelURL(in settings: AppSettings) -> URL? {
        let path = settings.localASRModelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        let isCatalogModel = ASRModelManifest.recommendedWhisperCpp.models.contains { $0.id == settings.localASRModelID }
        guard !isCatalogModel else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func modelReady(in settings: AppSettings, storeURL: URL) -> Bool {
        if let entry = selectedCatalogModel(in: settings, storeURL: storeURL), case .installed = entry.installState {
            return true
        }
        if let imported = importedModelURL(in: settings) {
            return FileManager.default.fileExists(atPath: imported.path)
        }
        return false
    }

    /// The model this Mac should start with (by its memory), or the first one listed.
    static func recommendedModel(storeURL: URL) -> ASRModelCatalogEntry? {
        let store = ASRModelStore(directoryURL: storeURL)
        let entries = (try? ASRModelCatalog(manifest: .recommendedWhisperCpp, store: store).entries) ?? []
        guard !entries.isEmpty else { return nil }
        let preferredID = RecognitionModelPresentation.recommendedModelID()
        return entries.first(where: { $0.id == preferredID }) ?? entries.first
    }

    static func settings(_ settings: AppSettings, using entry: ASRModelCatalogEntry) -> AppSettings {
        self.settings(settings, usingModelID: entry.id, path: entry.installedURL.path)
    }

    static func settings(_ settings: AppSettings, usingModelID id: String, path: String) -> AppSettings {
        var updated = settings
        updated.localASREnabled = settings.subtitleRecognitionMode != .platformOnly
        updated.localASRModelID = id
        updated.localASRModelPath = path
        return updated
    }

    /// A model already on this Mac to use instead of asking which one to download (see
    /// `RecognitionFirstModel.adoptionOrder`). Only the file picked is read to check it.
    static func installedModelToAdopt(storeURL: URL) -> (id: String, path: String)? {
        let library = ASRModelLibrary.withAddedModels(directoryURL: storeURL)
        let order = RecognitionFirstModel.adoptionOrder(
            onDisk: library.modelsOnDisk(),
            customIDs: Set(library.custom.map(\.id)),
            recommendedID: RecognitionModelPresentation.recommendedModelID()
        )
        for model in order {
            if let path = library.installedPath(id: model.id) { return (model.id, path) }
        }
        return nil
    }

    /// What the capability sheet shows for these settings and this download.
    @MainActor
    static func presentation(
        settings: AppSettings,
        download: LocalRecognitionModelDownload,
        storeURL: URL
    ) -> LocalRecognitionCapabilityPresentation {
        switch download.phase {
        case .cancelling:
            return .cancelling
        case .downloading(let progress):
            return .downloading(progress: progress)
        case .failed:
            return .failed(download.failureKind ?? .other)
        case .idle, .finished:
            break
        }
        guard runtimePath(in: settings) != nil else { return .runtimeMissing }
        if modelReady(in: settings, storeURL: storeURL) { return .enabled }
        return .modelRequired
    }
}

// MARK: - 从任务打开：开在主窗口上

/// The capability sheet for one waiting task, on the main window: the task is there, so
/// the answer is too (决定在哪个窗口开始，就在哪个窗口做完). It works on the saved settings;
/// a Settings window that is open takes the change into its draft like any other change
/// the main window makes.
struct LocalRecognitionTaskSetupSheet: View {
    @ObservedObject var model: ViewModel
    let queueID: UUID
    @ObservedObject private var download = LocalRecognitionModelDownload.shared
    @EnvironmentObject private var localizer: Localizer

    /// From a task, recognition becomes the way subtitles are made, as it did from Settings.
    private let targetMode: SubtitleRecognitionMode = .alwaysLocal
    private var storeURL: URL { LocalRecognitionReadiness.modelStoreURL }

    var body: some View {
        LocalRecognitionCapabilitySheet(
            presentation: LocalRecognitionReadiness.presentation(
                settings: model.settings,
                download: download,
                storeURL: storeURL
            ),
            canDismiss: download.phase != .cancelling,
            isForTask: true,
            onRecheck: recheck,
            onInstall: { start(modelID: $0) },
            onCancel: { download.cancel() },
            onRetry: retry,
            onUseAutomatic: { _ = model.applyQueuedRecognitionFallback(id: queueID, fallback: .platformSubtitles) },
            onUseCloud: {
                _ = model.applyQueuedRecognitionFallback(id: queueID, fallback: .cloudRecognition)
                // The service address and key are in Settings; it opens on that section with this task.
                model.openCloudASRSettings(forQueuedTaskID: queueID)
            },
            onContinueDownloadOnly: { _ = model.applyQueuedRecognitionFallback(id: queueID, fallback: .videoOnly) }
        )
        .onAppear {
            // A download already running is now for this task; an old failure is not shown again.
            download.retarget(request)
            if download.phase == .failed { download.acknowledge() }
            if LocalRecognitionReadiness.runtimePath(in: model.settings) == nil {
                _ = model.adoptExistingLocalASRRuntime()
            }
            enableIfReady()
        }
        .onChange(of: download.phase) { _, phase in
            // Finished while no Settings window took it: it was applied to the settings already.
            if phase == .idle { enableIfReady() }
        }
    }

    private var request: LocalRecognitionModelDownload.Request {
        .init(capabilityRequest: .queuedTask(queueID), targetMode: targetMode, origin: .capabilitySetup)
    }

    private func recheck() {
        if download.phase == .failed { download.acknowledge() }
        _ = model.adoptExistingLocalASRRuntime()
        enableIfReady()
    }

    /// Uses a model already on this Mac (no picker then), then turns recognition on and lets
    /// the task use it, once both the recognition program and a model are there.
    private func enableIfReady() {
        // Saving copies the whole settings: read the keys first, or empty ones would be
        // written back as removals.
        model.hydrateCredentials()
        var settings = model.settings
        if !LocalRecognitionReadiness.modelReady(in: settings, storeURL: storeURL),
           let installed = LocalRecognitionReadiness.installedModelToAdopt(storeURL: storeURL) {
            settings = LocalRecognitionReadiness.settings(settings, usingModelID: installed.id, path: installed.path)
        }
        let ready = LocalRecognitionReadiness.runtimePath(in: settings) != nil
            && LocalRecognitionReadiness.modelReady(in: settings, storeURL: storeURL)
        if ready {
            settings.localASREnabled = true
            settings.subtitleRecognitionMode = targetMode
        }
        if settings != model.settings {
            model.settings = settings
            guard model.saveSettings() else {
                // Settings may be closed: say it on this window, where the person is.
                model.showMainWindowWarning?(CoreL10n.t(L.Settings.saveFailed))
                return
            }
        }
        if ready {
            _ = model.refreshQueuedLocalRecognitionCapability(id: queueID)
        }
    }

    /// A model added from a Hugging Face link is downloaded again from its link: the
    /// built-in installer does not know its id.
    private func retry() {
        let modelID = download.modelID
        let link = download.request?.addedFromLink
        download.acknowledge()
        if let link {
            start(modelID: link.modelID, addedFromLink: link)
        } else if let modelID {
            start(modelID: modelID)
        } else if let entry = LocalRecognitionReadiness.recommendedModel(storeURL: storeURL) {
            start(modelID: entry.id)
        }
    }

    private func start(modelID: String, addedFromLink link: HuggingFaceModelMetadata? = nil) {
        guard !download.isRunning else { return }
        let storeURL = storeURL
        let model = model
        var request = request
        request.addedFromLink = link
        download.start(
            modelID: modelID,
            request: request,
            install: { modelID, progress in
                if let link {
                    return try await HuggingFaceModelImporter.install(link, modelsDirectory: storeURL, progress: progress)
                }
                let installer = ASRModelLibrary(directoryURL: storeURL).installer()
                return try await installer.installModel(id: modelID, progress: progress)
            },
            finishUnattended: { outcome, request in
                SettingsView.applyFinishedLocalRecognitionDownload(outcome, request: request, to: model)
            }
        )
    }
}
