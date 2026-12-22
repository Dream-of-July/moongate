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
    private let trash: @Sendable (URL) throws -> Void
    private var handler: (@MainActor (HostChange) -> Void)?
    private var subscriptions: Set<AnyCancellable> = []
    /// One time check per item: a phone that asks again while it runs (the
    /// player retries) waits for the same one.
    private var subtitleChecks: [UUID: Task<Void, Never>] = [:]

    convenience init(model: ViewModel, workspace: LibraryWorkspaceModel, adds: AddQueue, defaults: UserDefaults = .standard) {
        self.init(model: model, workspace: workspace, adds: adds, defaults: defaults) {
            _ = try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    }

    init(model: ViewModel, workspace: LibraryWorkspaceModel, adds: AddQueue, defaults: UserDefaults = .standard,
         trash: @escaping @Sendable (URL) throws -> Void) {
        self.model = model
        self.workspace = workspace
        self.adds = adds
        self.defaults = defaults
        self.trash = trash
    }

    var hostVersion: String { model.updater.currentVersion }

    func summarySettings(confirmed: Bool) -> AppSettings {
        model.settings.videoSummarySettings(confirmed: confirmed)
    }

    func resolveSummaryService(_ offer: VideoSummaryOffer) async throws -> AppSettings {
        try await AppSettings.resolveSummaryService(offer) { self.model.settings }
    }

    /// The add queue is made once with the library's models, so it names them.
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
        guard await workspace.jobStore.claimOwnership() else { return false }
        let roots = Set([ViewModel.appDownloadsDirectory, model.downloadsDirectory])
        for root in roots { HostVideoUpload.cleanInterrupted(in: root) }
        if workspace.accessProblem == nil, workspace.unreadableItemCount == 0, workspace.damagedFileURL == nil {
            PendingPhoneUpload.recoverAll(workspace.store, items: workspace.envelope.items)
        }
        return true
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

    func removeVideo(id: UUID, check: @escaping HostPairingCheck) async throws -> HostRemoval {
        do {
            try await workspace.trashFromPhone(id: id, check: check, trash: trash)
            return .completed
        } catch PhoneLibraryTrash.Problem.missing { return .missing }
        catch PhoneLibraryTrash.Problem.busy { return .busy }
        catch PhoneLibraryTrash.Problem.unsafe {
            return .refused(.init(.refused, "无法确认文件归属，请在 Mac 上检查资料库"))
        } catch {
            try check()
            return .partialFailure(.init(.hostError, "部分文件或记录未能移除，请在 Mac 上检查"))
        }
    }

    func prepareUpload(_ upload: HostVideoUpload) throws -> URL {
        try upload.check()
        guard workspace.isLoaded, workspace.accessProblem == nil else {
            throw HostTransferFailure(.refused, HostReprocessRefusal.libraryUnavailable.message)
        }
        _ = try uploadConfiguration(upload)
        return model.downloadsFolderForNewWork().folder.standardizedFileURL
    }

    /// Rebuild after transfer as the Mac's settings may have changed. Use
    /// the local import popover's recognition policy and remembered options.
    private func uploadConfiguration(_ upload: HostVideoUpload) throws -> QueuedProcessingConfiguration? {
        guard upload.request.transcribe else { return nil }
        model.hydrateCredentials()
        let remembered = AddOptions.load(from: defaults, settings: model.settings)
        guard let recognition = workspace.importRecognition else {
            throw HostTransferFailure(.refused, "请先在 Mac 上设置字幕识别")
        }
        let choice: AddChoice = remembered.burnsIn ? .burnIn : .subtitleFile
        guard var configuration = remembered.configuration(for: choice, settings: model.settings) else {
            throw HostTransferFailure(.refused, "Mac 现在无法处理这个视频")
        }
        configuration.subtitleSourcePolicy = recognition == .cloudASR ? .cloudASR : .forceLocalASR
        let run = plan(for: configuration)
        let options = HostAddChoice(output: Self.output(choice), targetLanguage: remembered.targetLanguage,
                                    screenText: remembered.screenText, glosses: remembered.glosses)
        if let problem = PaidStepPlanner.problem(with: run, choice: options) {
            throw HostTransferFailure(.refused, problem)
        }
        let paid = run.paidPlan
        try upload.request.approve(paid.steps, service: paid.service)
        return configuration
    }

    func importUpload(_ upload: HostVideoUpload, file: URL, root: URL) async throws -> HostUploadReply {
        try upload.check()
        guard workspace.accessProblem == nil, root == model.downloadsFolderForNewWork().folder.standardizedFileURL,
              EmptyFolderCleanup.realPath(root.path) == root.path, EmptyFolderCleanup.realPath(file.path) == file.path,
              EmptyFolderCleanup.isStrictlyInside(file.path, root.path) else {
            throw HostTransferFailure(.refused, "Mac 上的导入目录已更改，请重新上传")
        }
        let configuration = try uploadConfiguration(upload)
        let settings = model.settings
        let name = upload.request.fileName as NSString
        let pending = try PendingPhoneUpload(file: file, id: upload.itemID, root: root,
                                             ext: name.pathExtension.lowercased(), byteCount: upload.request.byteCount)
        try upload.check()
        try pending.promote(file, store: workspace.store)
        let taskID: UUID?
        do {
            taskID = try await LocalVideoImport.admit(
                pending.destination, root: root, rootPath: DownloadsFolder.storedPath(for: root),
                title: name.deletingPathExtension, itemID: upload.itemID, configuration: configuration,
                settings: settings, store: workspace.store, queue: model.queue, check: upload.check
            )
        } catch {
            // A failed rollback may still have a record. Keep its file.
            if let saved = try? await workspace.store.load(), await workspace.store.unreadableItemCount == 0,
               await workspace.store.damagedFileURL == nil {
                pending.recover(workspace.store, items: saved.items)
            }
            throw error
        }
        pending.finish(workspace.store)
        try await workspace.reloadLibrary()
        return HostUploadReply(itemID: upload.itemID.uuidString, taskID: taskID.map { HostTaskRef.queue($0).id })
    }

    func libraryRecords(resolvingFiles: Bool) -> [HostLibraryRecord] {
        workspace.envelope.items.map { record(for: $0, resolvingFiles: resolvingFiles) }
    }

    func libraryRecord(id: UUID) -> HostLibraryRecord? {
        workspace.envelope.items.first { $0.id == id }.map { record(for: $0, resolvingFiles: true) }
    }

    private func record(for item: MoongateCore.LibraryItem, resolvingFiles: Bool) -> HostLibraryRecord {
        var files: [HostArtifactFile] = []
        if resolvingFiles, let version = item.phoneVersion {
            files = version.artifacts.compactMap { artifact in
                workspace.absoluteURL(for: artifact).map {
                    HostArtifactFile(artifact: artifact, url: $0, root: workspace.root(of: artifact))
                }
            }
        }
        return HostLibraryRecord(item: item, live: workspace.liveProcessing[item.id], files: files)
    }

    /// The cover the main window already has on disk; nothing is fetched.
    func prepareSubtitlesForPhone(itemID: UUID) async {
        if let running = subtitleChecks[itemID] { return await running.value }
        let check = Task { [workspace] in await workspace.repairSubtitleClockBeforeReuse(itemID: itemID) }
        subtitleChecks[itemID] = check
        await check.value
        subtitleChecks[itemID] = nil
    }

    func cachedCover(itemID: UUID) async -> Data? {
        guard let item = workspace.envelope.items.first(where: { $0.id == itemID }) else { return nil }
        return await BrowseModel.cachedCoverData(for: item, in: workspace)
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
            HostAddDefaults.Language(code: code, name: Self.phoneLanguageName(code))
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

    func queuedAddLinks(in links: [String]) -> Set<String> {
        guard adds.isRestored else { return [] }
        let known = model.queue.activeAddIntake().links.union(adds.inFlight.map(\.link))
        return known.intersection(links)
    }

    func submitAdd(links: [String], choice: HostAddChoice) -> [HostAddAdmission]? {
        // Before the links from the last run are back, an add would read
        // their file itself, in a copy of the app that may not own it.
        guard adds.isRestored, !links.isEmpty, let configuration = configuration(for: choice) else { return nil }
        return adds.add(links, configuration: configuration, active: model.queue.activeAddIntake()).map { row in
            let disposition: HostAddAdmission.Disposition = switch row.admission {
            case .added: .added
            case .retried: .retried
            case .alreadyQueued: .alreadyQueued
            case .pendingResolution: .pendingResolution
            }
            return HostAddAdmission(link: row.link, disposition: disposition)
        }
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
            setupProblem: translates && AddPopoverModel.translationSetupProblem(in: model.settings) != nil
                ? PaidStepPlanner.translationNotSetUp : nil
        )
    }

    // The iPhone app is in Chinese only, and every sentence the host sends
    // it is too; text in the Mac's interface language would mix into it.

    /// A language's name as the phone shows it, whatever the Mac's language.
    static func phoneLanguageName(_ code: String) -> String {
        TranslationTargetLanguages.nameKey(for: code).map { LocalizedStrings.string($0, language: .zhHans) } ?? code
    }

    nonisolated static func addChoice(_ output: HostAddChoice.Output) -> AddChoice {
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

    // MARK: Processing again

    func reprocessDefaults(itemID: UUID) -> HostReprocessDefaults? {
        guard workspace.libraryItem(id: itemID) != nil else { return nil }
        let original = workspace.configuration(for: itemID)
        // What the sheet's controls open with (`ProcessingOptionsSheet`).
        let subtitles = ProcessingSubtitleChoice(reading: original, defaultLanguage: workspace.defaultTargetLanguage)
        let choice = HostReprocessChoice(
            output: Self.output(subtitles.choice),
            targetLanguage: subtitles.language,
            resolution: original.resolutionChoice,
            format: HostReprocessChoice.Format(rawValue: original.formatChoice.rawValue),
            subtitleStyle: SubtitleStyle(rawValue: original.subtitleStyle ?? workspace.defaultSubtitleStyle),
            recognition: HostReprocessChoice.Recognition(
                rawValue: DownloadRecognitionChoice(subtitleSource: original.subtitleSource).rawValue
            )
        )
        let languages = TranslationTargetLanguages.choices(including: subtitles.language).map { code in
            HostAddDefaults.Language(code: code, name: Self.phoneLanguageName(code))
        }
        return HostReprocessDefaults(
            choice: choice,
            languages: languages,
            keepsCurrentQuality: original.resolutionChoice == nil,
            offersUntranslatedFile: ProcessingSubtitleChoice.offersUntranslatedFile(isQueued: false, original: original),
            unavailable: reprocessUnavailable(itemID: itemID)
        )
    }

    func submitReprocess(
        itemID: UUID, choice: HostReprocessChoice, approve: @Sendable (PaidStepPlanner.Plan) throws -> Void
    ) async throws -> HostReprocessOutcome {
        guard workspace.libraryItem(id: itemID) != nil else { return .refused(.gone) }
        if let refusal = reprocessUnavailable(itemID: itemID) { return .refused(refusal) }
        // The checks below read the service keys, as a run will.
        model.hydrateCredentials()
        let original = workspace.configuration(for: itemID)
        guard let draft = Self.reprocessDraft(
            for: choice, original: original,
            defaultLanguage: workspace.defaultTargetLanguage, defaultStyle: workspace.defaultSubtitleStyle
        ) else { return .refused(.unsupportedChoice) }
        // Said in the phone's words before the workspace says it in the Mac's.
        guard let plan = workspace.reprocessPlan(itemID: itemID, draft: draft), !plan.steps.isEmpty else {
            return .refused(.noChange)
        }
        if plan.steps.contains(.refreshVideo), workspace.libraryItem(id: itemID)?.source?.supportsRestart != true {
            return .refused(.needsOriginalLink)
        }
        var paid = PaidStepPlanner.Plan.free
        do {
            // After the subtitle clock repair, in the turn that enqueues.
            try await workspace.createReprocessTaskFromPhone(itemID: itemID, configuration: draft) { item, plan in
                if let refusal = reprocessUnavailable(itemID: itemID) ?? reprocessProblem(plan, draft: draft, item: item) {
                    throw PhoneReprocessRefusal(refusal: refusal)
                }
                let cost = reprocessCost(plan, draft: draft, item: item)
                try approve(cost)
                paid = cost
            }
        } catch let refused as PhoneReprocessRefusal {
            return .refused(refused.refusal)
        } catch let refused as LibraryWorkspaceModel.ReprocessRefusal {
            // The phone shows Chinese only.
            return .refused(.failed(CoreL10n.language == .zhHans ? refused.message : nil))
        }
        return .started(paid)
    }

    private struct PhoneReprocessRefusal: Error {
        let refusal: HostReprocessRefusal
    }

    /// The Mac would not offer 重新处理 for the item now.
    private func reprocessUnavailable(itemID: UUID) -> HostReprocessRefusal? {
        if workspace.accessProblem != nil { return .libraryUnavailable }
        if workspace.processing(for: itemID)?.state.isActive == true { return .busy }
        if !workspace.browseItemFacts.canReprocess(itemID) { return .noVideo }
        if workspace.retimingSubtitleItemIDs.contains(itemID) { return .retiming }
        return nil
    }

    /// What would stop the pass, or open a sheet or settings on the Mac
    /// instead (the phone cannot answer those).
    private func reprocessProblem(
        _ plan: ReprocessPlan, draft: LibraryProcessingConfiguration, item: MoongateCore.LibraryItem
    ) -> HostReprocessRefusal? {
        if plan.steps.isEmpty { return .noChange }
        if plan.steps.contains(.refreshVideo), item.source?.supportsRestart != true { return .needsOriginalLink }
        if workspace.reprocessNeedsMissingBurner(configuration: draft, plan: plan) { return .needsBurner }
        let previous = item.latestVersion?.processing.configuration ?? LibraryProcessingConfiguration()
        if PaidStepPlanner.reprocessRecognizesInCloud(steps: plan.steps, configuration: draft, previous: previous),
           !model.queue.hasCloudASRGenerator {
            return .cloudRecognitionNotSetUp
        }
        let settings = model.settings
        if plan.steps.contains(.translate), AddPopoverModel.translationSetupProblem(in: settings) != nil {
            return .translationNotSetUp
        }
        if reprocessCost(plan, draft: draft, item: item).steps.contains(.screenText),
           settings.screenTextJudgement == .textWithScreenshots, !settings.screenTextScreenshotConsentAccepted {
            return .screenshotConsentNeeded
        }
        return nil
    }

    private func reprocessCost(
        _ plan: ReprocessPlan, draft: LibraryProcessingConfiguration, item: MoongateCore.LibraryItem
    ) -> PaidStepPlanner.Plan {
        PaidStepPlanner.reprocess(
            steps: plan.steps,
            configuration: draft,
            previous: item.latestVersion?.processing.configuration ?? LibraryProcessingConfiguration(),
            settings: model.settings
        )
    }

    /// The options the 重新处理 sheet would make from the same choices
    /// (`ProcessingOptionsSheet`); nil for a choice it does not offer.
    /// `defaultLanguage` and `defaultStyle` are the app's, for options that
    /// leave them open.
    nonisolated static func reprocessDraft(
        for choice: HostReprocessChoice, original: LibraryProcessingConfiguration,
        defaultLanguage: String, defaultStyle: String
    ) -> LibraryProcessingConfiguration? {
        let shown = ProcessingSubtitleChoice(reading: original, defaultLanguage: defaultLanguage)
        let offersUntranslatedFile = ProcessingSubtitleChoice.offersUntranslatedFile(isQueued: false, original: original)
        let output = Self.addChoice(choice.output)
        // 只要视频 keeps the language the menu showed, as the sheet does.
        let language = output == .videoOnly ? shown.language : choice.targetLanguage
        if output != .videoOnly, let language,
           !TranslationTargetLanguages.choices(including: shown.language).contains(language) {
            return nil
        }
        if output == .subtitleFile, language == nil, !offersUntranslatedFile { return nil }
        var draft = ProcessingSubtitleChoice(choice: output, language: language)
            .applied(to: original, original: original, defaultLanguage: defaultLanguage)

        let format = choice.format.flatMap { DownloadFormatChoice(rawValue: $0.rawValue) } ?? original.formatChoice
        (draft.outputFormat, draft.quality) = original.choosing(
            format: format, resolution: choice.resolution ?? original.resolutionChoice, isFinished: true
        )

        let mode = ChineseSubtitleMode(rawValue: draft.subtitleMode ?? "") ?? .off
        // 字幕样式 is offered for burned translations only.
        if let style = choice.subtitleStyle, mode.requiresTranslation, mode.requiresBurner,
           style.rawValue != (original.subtitleStyle ?? defaultStyle) {
            draft.subtitleStyle = style.rawValue
        }
        // 字幕识别 is offered whenever there are subtitles.
        if let raw = choice.recognition, mode != .off,
           let picked = DownloadRecognitionChoice(rawValue: raw.rawValue),
           picked != DownloadRecognitionChoice(subtitleSource: original.subtitleSource) {
            switch picked {
            case .local: draft.subtitleSource = SubtitleSourceKind.localASR.rawValue
            case .cloud: draft.subtitleSource = SubtitleSourceKind.cloudASR.rawValue
            // Away from an explicit choice: the pass picks again.
            case .automatic: draft.subtitleSource = nil
            }
        }
        return draft
    }

    static func output(_ choice: AddChoice) -> HostAddChoice.Output {
        switch choice {
        case .videoOnly: .videoOnly
        case .subtitleFile: .subtitleFile
        case .burnIn: .burnIn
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
