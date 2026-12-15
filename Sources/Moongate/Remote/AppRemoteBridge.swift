import Combine
import Foundation
import MoongateCore
import MoongateRemoteHost
import Observation

/// The app's side of the phone service: what a paired iPhone may see and do,
/// read from and handed to the same models the main window uses.
///
/// This is the only place in the app that hands the phone's links to the add
/// queue and the phone's controls to the task queue. A phone adds a link the
/// way the add popover does (`AddQueue.add`), so it is read, checked for
/// duplicates and kept across a quit like any other. It never starts a run
/// itself, and the paid rules are checked again here, in the same main-actor
/// turn that runs the control: resume and every retry are refused while a task
/// waits for a paid yes, and only `confirmPaid` continues it.
@MainActor
final class AppRemoteBridge: RemoteAppBridge {
    private let model: ViewModel
    private let workspace: LibraryWorkspaceModel
    private let adds: AddQueue
    private let defaults: UserDefaults
    private var handler: (@MainActor (HostChange) -> Void)?
    private var subscriptions: Set<AnyCancellable> = []

    init(model: ViewModel, workspace: LibraryWorkspaceModel, adds: AddQueue, defaults: UserDefaults = .standard) {
        self.model = model
        self.workspace = workspace
        self.adds = adds
        self.defaults = defaults
    }

    var hostVersion: String { model.updater.currentVersion }

    /// The add queue is made once per main window, so it names the window's models.
    var attachmentID: ObjectIdentifier { ObjectIdentifier(adds) }

    /// Waits for the library and the links from the last run, then says
    /// whether this copy of the app owns the task records (another running
    /// copy may).
    func waitUntilReady() async -> Bool {
        while !(workspace.isLoaded && adds.isRestored) {
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return false
            }
        }
        return await workspace.jobStore.claimOwnership()
    }

    // MARK: Changes

    func observeChanges(_ handler: @escaping @MainActor (HostChange) -> Void) {
        self.handler = handler
        guard subscriptions.isEmpty else { return }
        // `@Published` sends before the value is set; the host reads the new
        // values a turn later.
        workspace.$envelope
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.handler?(.library) } }
            .store(in: &subscriptions)
        workspace.$liveProcessing
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.handler?(.library) } }
            .store(in: &subscriptions)
        model.queue.$items
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.handler?(.tasks) } }
            .store(in: &subscriptions)
        // What a retry would pay for follows the service setup.
        model.$settings
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.handler?(.tasks) } }
            .store(in: &subscriptions)
        observeAdds()
    }

    private func observeAdds() {
        withObservationTracking {
            _ = adds.entries
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handler?(.tasks)
                self.observeAdds()
            }
        }
    }

    // MARK: Library

    func libraryRecords(resolvingFiles: Bool) -> [HostLibraryRecord] {
        workspace.envelope.items.map { record(for: $0, resolvingFiles: resolvingFiles) }
    }

    func libraryRecord(id: UUID) -> HostLibraryRecord? {
        workspace.envelope.items.first { $0.id == id }.map { record(for: $0, resolvingFiles: true) }
    }

    private func record(for item: MoongateCore.LibraryItem, resolvingFiles: Bool) -> HostLibraryRecord {
        var files: [HostArtifactFile] = []
        if resolvingFiles, let version = item.latestVersion {
            files = version.artifacts.compactMap { artifact in
                workspace.absoluteURL(for: artifact).map {
                    HostArtifactFile(artifact: artifact, url: $0, root: workspace.root(of: artifact))
                }
            }
        }
        return HostLibraryRecord(item: item, live: workspace.liveProcessing[item.id], files: files)
    }

    /// The cover the main window already has on disk; nothing is fetched.
    func cachedCover(itemID: UUID) async -> Data? {
        guard let item = workspace.envelope.items.first(where: { $0.id == itemID }) else { return nil }
        if let text = item.thumbnail?.urlString, let url = URL(string: text), !url.isFileURL,
           let data = await CoverDiskCache.shared.data(for: CoverCacheKey.remote(url)) {
            return data
        }
        guard let fileURL = BrowseModel.coverVideoURL(for: item, in: workspace) else { return nil }
        let modifiedAt = await Task.detached(priority: .utility) {
            (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }.value
        guard let modifiedAt else { return nil }
        return await CoverDiskCache.shared.data(for: CoverCacheKey.videoFrame(fileURL: fileURL, modifiedAt: modifiedAt))
    }

    // MARK: Tasks

    func taskFacts() -> [TaskFacts] {
        let queue = model.queue
        let current = model.settings
        let cloud = queue.hasCloudASRGenerator
        return queue.items.map { item in
            TaskFacts(
                item: item,
                // What a retry runs with: the queue refreshes the service
                // setup the same way before it starts again.
                retrySettings: QueuedProcessingConfiguration.refreshingServiceSettings(of: item.settings, from: current),
                cloudRecognitionAvailable: cloud,
                hasComponentRepair: queue.componentRepair(for: item.id)?.isAutomatic == true
            )
        }
    }

    func pendingAdds() -> [HostPendingAdd] {
        adds.entries.map { entry in
            let state: HostPendingAdd.State
            switch entry.state {
            case .waiting: state = .waiting
            case .preparingComponents: state = .preparing
            case .resolving: state = .reading
            case .updatingComponents: state = .updatingComponents
            case .failed(let issue): state = .failed(issue.reason)
            }
            return HostPendingAdd(
                id: entry.id,
                link: entry.link,
                title: entry.failure?.title,
                state: state,
                addedAt: entry.addedAt,
                // Only a failed link offers a retry, which starts the run it was added with.
                plan: entry.failure == nil ? nil : plan(for: entry.configuration)
            )
        }
    }

    // MARK: Adding

    func addDefaults() -> HostAddDefaults {
        // A run reads the saved keys too; the check must see what it will see.
        model.hydrateCredentials()
        let settings = model.settings
        let remembered = AddOptions.load(from: defaults, settings: settings)
        let glossesWork = GlossAvailability.of(settings).isAvailable
        // On-screen text that would send screenshots needs a yes the phone
        // cannot give; the phone's add would be turned down, so it is not
        // offered from there (the Mac's own add asks for it).
        let screenTextWorks = settings.screenTextJudgement != .textWithScreenshots
            || settings.screenTextScreenshotConsentAccepted
        let choice = HostAddChoice(
            output: Self.output(forStoredMode: settings.lastSubtitleMode),
            targetLanguage: remembered.targetLanguage,
            resolution: remembered.resolution,
            screenText: remembered.screenText && remembered.offersScreenText && screenTextWorks,
            glosses: remembered.glosses && remembered.offersGlosses && glossesWork
        )
        let languages = TranslationTargetLanguages.choices(including: remembered.targetLanguage).map { code in
            HostAddDefaults.Language(
                code: code,
                name: TranslationTargetLanguages.nameKey(for: code).map { CoreL10n.t($0) } ?? code
            )
        }
        return HostAddDefaults(
            choice: choice,
            languages: languages,
            canTranslate: AddPopoverModel.translationSetupProblem(in: settings) == nil,
            settings: settings
        )
    }

    func addPlan(for choice: HostAddChoice) -> HostAddPlan? {
        model.hydrateCredentials()
        return configuration(for: choice).map(plan(for:))
    }

    func submitAdd(links: [String], choice: HostAddChoice) -> Bool {
        // Before the links from the last run are back, an add would read
        // their file itself, in a copy of the app that may not own it.
        guard adds.isRestored, !links.isEmpty, let configuration = configuration(for: choice) else { return false }
        adds.add(links, configuration: configuration)
        return true
    }

    /// The task configuration the add popover would make for the same
    /// choices; nil for a choice it cannot make.
    private func configuration(for choice: HostAddChoice) -> QueuedProcessingConfiguration? {
        let settings = model.settings
        let remembered = AddOptions.load(from: defaults, settings: settings)
        if let language = choice.targetLanguage,
           !TranslationTargetLanguages.choices(including: remembered.targetLanguage).contains(language) {
            return nil
        }
        let options = AddOptions(
            targetLanguage: choice.targetLanguage,
            resolution: choice.resolution ?? remembered.resolution,
            screenText: choice.screenText,
            glosses: choice.glosses
        )
        return options.configuration(for: Self.addChoice(choice.output), settings: settings)
    }

    /// What a run with this configuration would use, worked out from the
    /// settings it would freeze. The recognition model is left out: it does
    /// not change what is paid, and resolving it would look on disk.
    private func plan(for configuration: QueuedProcessingConfiguration) -> HostAddPlan {
        var planning = configuration
        planning.transcriptionModel = nil
        let settings = planning.applying(to: model.settings)
        let translates = configuration.subtitleMode.requiresTranslation
        return HostAddPlan(
            settings: settings,
            translates: translates,
            picksSubtitleSource: configuration.picksSubtitleSource,
            policy: configuration.subtitleSourcePolicy,
            cloudRecognitionAvailable: model.queue.hasCloudASRGenerator
                || (settings.cloudASREnabled && settings.cloudASRConsentAccepted),
            setupProblem: translates ? AddPopoverModel.translationSetupProblem(in: model.settings) : nil
        )
    }

    static func addChoice(_ output: HostAddChoice.Output) -> AddChoice {
        switch output {
        case .videoOnly: .videoOnly
        case .subtitleFile: .subtitleFile
        case .burnIn: .burnIn
        }
    }

    /// The last subtitle choice made in Settings, as one of the three outputs.
    static func output(forStoredMode raw: String?) -> HostAddChoice.Output {
        switch raw.flatMap(ChineseSubtitleMode.init(rawValue:)) {
        case .srtOnly?: .subtitleFile
        case .burnIn?, .burnOriginal?: .burnIn
        case .off?, nil: .videoOnly
        }
    }

    // MARK: Controls

    @discardableResult
    func perform(_ action: HostQueueAction, on task: HostTaskRef) -> Bool {
        switch task {
        case .queue(let id): return performOnQueue(action, id: id)
        case .pendingAdd(let id): return performOnPendingAdd(action, id: id)
        }
    }

    private func performOnQueue(_ action: HostQueueAction, id: UUID) -> Bool {
        let queue = model.queue
        guard let item = queue.items.first(where: { $0.id == id }) else { return false }
        // Resume and retry continue a task that waits for a paid step without
        // asking (`PipelineRunner.resume` / `retry`), and choosing the
        // subtitle starts a new run; only the explicit yes may continue it.
        let awaitsPaidYes = item.awaitingPaidConfirmation != nil
        switch action {
        case .confirmPaid:
            return awaitsPaidYes && queue.confirmPaid(id)
        case .resume, .retry, .retryRepairingComponents, .usePlatformSubtitles, .useGeneratedSubtitles:
            guard !awaitsPaidYes else { return false }
        case .pause, .cancel, .remove:
            break
        }
        switch action {
        case .pause:
            return queue.pause(id)
        case .resume:
            return queue.resume(id)
        case .cancel:
            queue.cancel(id)
            return true
        case .remove:
            queue.remove(id)
            return true
        case .retry:
            queue.retry(id)
            return true
        case .retryRepairingComponents:
            guard let repair = queue.componentRepair(for: id), repair.isAutomatic else { return false }
            return queue.retryRepairingComponents(id, repair: repair)
        case .usePlatformSubtitles:
            return queue.choosePlatformTargetSubtitle(id, use: .platform)
        case .useGeneratedSubtitles:
            return queue.choosePlatformTargetSubtitle(id, use: .ai)
        case .confirmPaid:
            return false
        }
    }

    private func performOnPendingAdd(_ action: HostQueueAction, id: UUID) -> Bool {
        guard let entry = adds.entry(id) else { return false }
        switch action {
        case .remove:
            adds.remove(id)
            return true
        case .retry:
            guard entry.failure != nil else { return false }
            adds.retry(id)
            return true
        case .pause, .resume, .cancel, .retryRepairingComponents, .usePlatformSubtitles, .useGeneratedSubtitles, .confirmPaid:
            return false
        }
    }
}
