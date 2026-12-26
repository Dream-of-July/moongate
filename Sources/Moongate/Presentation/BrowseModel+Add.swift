import Foundation
import MoongateCore
import Observation

// MARK: Choice

/// The three ways to add a video. The panel shows the one its own remembered
/// options make (`AddOptions.choice`); Settings' last subtitle mode never
/// leaks in. 1, 2 and 3 still start one of them straight away.
enum AddChoice: Int, CaseIterable, Identifiable {
    case videoOnly = 1
    case subtitleFile = 2
    case burnIn = 3

    var id: Int { rawValue }

    /// The one place where a choice becomes an existing subtitle outcome, and
    /// through `DownloadOptionsDraft` a subtitle mode. A subtitle file without
    /// translation is the "no subtitle processing" mode that still fetches
    /// the subtitle (see `keepsSourceSubtitle`): the pipeline then keeps the
    /// source or recognized subtitle as the item's subtitle file. nil would
    /// mean a combination the pipeline cannot run; none is left.
    func subtitleOutcome(translatingTo language: String?) -> DownloadSubtitleOutcome? {
        switch (self, language) {
        case (.videoOnly, _): DownloadSubtitleOutcome.none
        case (.subtitleFile, nil): DownloadSubtitleOutcome.none
        case (.subtitleFile, _): .translatedFile
        case (.burnIn, nil): .original
        case (.burnIn, _): .embeddedTranslation
        }
    }

    /// The choice wants the subtitle in its original language only.
    func keepsSourceSubtitle(translatingTo language: String?) -> Bool {
        self == .subtitleFile && language == nil
    }

    /// The choice needs subtitles at all: a local video then has to be recognized.
    var needsSubtitles: Bool { self != .videoOnly }

    var titleKey: String {
        switch self {
        case .videoOnly: L.Add.videoOnly
        case .subtitleFile: L.Add.subtitleFile
        case .burnIn: L.Add.burnIn
        }
    }

    var detailKey: String {
        switch self {
        case .videoOnly: L.Add.videoOnlyDetail
        case .subtitleFile: L.Add.subtitleFileDetail
        case .burnIn: L.Add.burnInDetail
        }
    }

    var symbol: String {
        switch self {
        case .videoOnly: "play.rectangle"
        case .subtitleFile: "captions.bubble"
        case .burnIn: "rectangle.badge.plus"
        }
    }
}

// MARK: Remembered options

/// What the panel shows: whether to make subtitles, how they are shown,
/// target language, quality, on-screen translation and term glosses. All are
/// remembered for the next add; until then subtitles are made, shown
/// separately (they can be turned off), language and quality follow
/// Settings, and the two switches are off.
struct AddOptions: Equatable {
    /// A translation target such as "zh-Hans", or nil for no translation.
    var targetLanguage: String?
    var resolution: DownloadResolution
    /// 画面翻译: also translate the important text in the picture. It only
    /// takes effect for a choice that translates (see `configuration(for:)`).
    var screenText = false
    /// 名词注释: also explain the names a viewer probably does not know. It
    /// only takes effect for a choice that translates, with a service that
    /// can look things up (see `configuration(for:)`).
    var glosses = false
    /// 字幕: false is 不要字幕, the video only. The language is kept for
    /// when subtitles are wanted again.
    var subtitles = true
    /// 字幕显示: true is 压进画面, false 可开关.
    var burnsIn = false

    private static let subtitlesKey = "add.subtitles"
    private static let burnInKey = "add.burnIn"
    private static let languageKey = "add.targetLanguage"
    private static let resolutionKey = "add.resolution"
    private static let screenTextKey = "add.screenText"
    private static let glossesKey = "add.glosses"
    private static let noTranslation = "none"

    /// On-screen translation sits beside translated subtitles, so it is only
    /// offered while a translation language is chosen.
    var offersScreenText: Bool { targetLanguage != nil }
    /// Glosses go into the translated subtitles, so they are offered with them too.
    var offersGlosses: Bool { targetLanguage != nil }

    /// The choice the panel's 添加 starts.
    var choice: AddChoice {
        guard subtitles else { return .videoOnly }
        return burnsIn ? .burnIn : .subtitleFile
    }

    static func load(from defaults: UserDefaults, settings: AppSettings) -> Self {
        let language: String?
        switch defaults.string(forKey: languageKey) {
        case nil: language = settings.translationTargetLanguage
        case noTranslation?: language = nil
        case let stored?: language = stored
        }
        let resolution = defaults.string(forKey: resolutionKey).flatMap(DownloadResolution.init(rawValue:))
            ?? settings.defaultDownloadResolution
        return Self(
            targetLanguage: language,
            resolution: resolution,
            screenText: defaults.bool(forKey: screenTextKey),
            glosses: defaults.bool(forKey: glossesKey),
            subtitles: defaults.object(forKey: subtitlesKey) as? Bool ?? true,
            burnsIn: defaults.bool(forKey: burnInKey)
        )
    }

    func save(to defaults: UserDefaults) {
        defaults.set(targetLanguage ?? Self.noTranslation, forKey: Self.languageKey)
        defaults.set(resolution.rawValue, forKey: Self.resolutionKey)
        defaults.set(screenText, forKey: Self.screenTextKey)
        defaults.set(glosses, forKey: Self.glossesKey)
        defaults.set(subtitles, forKey: Self.subtitlesKey)
        defaults.set(burnsIn, forKey: Self.burnInKey)
    }

    /// The task configuration for a choice, built the way the old sheet
    /// builds it: Settings first, then what the popover changed.
    func configuration(for choice: AddChoice, settings: AppSettings) -> QueuedProcessingConfiguration? {
        guard let outcome = choice.subtitleOutcome(translatingTo: targetLanguage) else { return nil }
        var draft = DownloadOptionsDraft.defaults(from: settings)
        draft.subtitleOutcome = outcome
        if let targetLanguage { draft.targetLanguage = targetLanguage }
        draft.resolution = resolution
        // The draft drops it again for an outcome without translation.
        draft.screenText = screenText
        // A remembered switch does nothing with a service that cannot look things up:
        // the toggle shows as off and disabled then, and the task must match it.
        draft.glosses = glosses && GlossAvailability.of(settings).isAvailable
        var configuration = draft.queuedConfiguration()
        configuration.keepsSourceSubtitle = choice.keepsSourceSubtitle(translatingTo: targetLanguage)
        return configuration
    }
}

// MARK: Popover

/// One add draft, which the native file picker can temporarily hide.
@MainActor
@Observable
final class AddPopoverModel {
    enum Pick: Equatable {
        /// Close the popover and add these links.
        case start(links: [String], configuration: QueuedProcessingConfiguration)
        /// Close the popover and import these video files; no configuration:
        /// the video only, nothing runs.
        case importFiles([URL], configuration: QueuedProcessingConfiguration?)
        /// Translation is needed and not set up: stay open and say so.
        case needsTranslationSetup
        /// Local videos have no subtitles to download, and neither local nor
        /// cloud recognition is ready: stay open and say so.
        case needsRecognitionSetup
        case unavailable
        case noLinks
    }

    /// Video files being imported instead of links. Empty for links.
    let files: [URL]
    /// How imported videos get subtitles: recognition on this Mac or in the
    /// cloud, whichever is ready. nil: neither is.
    let importRecognition: SubtitleSourceKind?

    var linkText: String
    /// A per-draft choice, not a default for the next add popover.
    var saveVideo = true
    /// Links that came with the popover are shown, not edited, so number keys
    /// pick a choice straight away.
    var isEditingLinks: Bool
    var options: AddOptions {
        didSet { if options != oldValue { options.save(to: defaults) } }
    }
    /// The choice being started. Always nil when the popover opens (the
    /// options only say what 添加 would start).
    private(set) var choice: AddChoice?
    /// Set when a pick needed translation that is not set up.
    private(set) var translationProblem: String?
    /// Set when a pick for local videos needed recognition that is not set up.
    private(set) var recognitionProblem = false
    /// Shown while the person is asked whether screenshots may be uploaded.
    var isAskingScreenTextConsent = false

    @ObservationIgnored private let defaults: UserDefaults

    init(links: [String], settings: AppSettings, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        files = []
        importRecognition = nil
        linkText = links.joined(separator: "\n")
        isEditingLinks = links.isEmpty
        options = AddOptions.load(from: defaults, settings: settings)
    }

    /// The popover for video files dropped on the window or chosen with
    /// File > Import Video. The same three choices; there are no links.
    init(
        files: [URL],
        recognition: SubtitleSourceKind?,
        settings: AppSettings,
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        self.files = files
        importRecognition = recognition
        linkText = ""
        isEditingLinks = false
        options = AddOptions.load(from: defaults, settings: settings)
    }

    var isImportingFiles: Bool { !files.isEmpty }

    /// A local video is imported, not downloaded, so the first choice says so.
    func titleKey(for choice: AddChoice) -> String {
        isImportingFiles && choice == .videoOnly ? L.Import.videoOnly : choice.titleKey
    }

    /// Quality only applies to a download: an import keeps the file as it is,
    /// and changing it here would quietly change later downloads.
    var showsQualityPicker: Bool { !isImportingFiles }

    var links: [String] { ViewModel.extractURLs(from: linkText) }

    /// Links pasted or dropped while the popover is open join the others.
    func append(_ text: String) {
        let existing = links
        let added = ViewModel.extractURLs(from: text).filter { !existing.contains($0) }
        guard !added.isEmpty else { return }
        linkText = (existing + added).joined(separator: "\n")
    }

    /// 添加: starts what the options show.
    func start(settings: AppSettings) -> Pick {
        pick(options.choice, settings: settings)
    }

    /// `settings` should already carry the credentials, so the translation
    /// check sees what a run would see.
    func pick(_ choice: AddChoice, settings: AppSettings) -> Pick {
        let links = links
        guard isImportingFiles || !links.isEmpty else { return .noLinks }
        guard var configuration = options.configuration(for: choice, settings: settings) else { return .unavailable }
        if isImportingFiles, choice.needsSubtitles {
            guard let importRecognition else {
                recognitionProblem = true
                translationProblem = nil
                return .needsRecognitionSetup
            }
            configuration.subtitleSourcePolicy = importRecognition == .cloudASR ? .cloudASR : .forceLocalASR
        }
        recognitionProblem = false
        if configuration.subtitleMode.requiresTranslation,
           let problem = Self.translationSetupProblem(in: settings) {
            translationProblem = problem
            return .needsTranslationSetup
        }
        translationProblem = nil
        self.choice = choice
        if isImportingFiles {
            return .importFiles(files, configuration: choice.needsSubtitles ? configuration : nil)
        }
        return .start(links: links, configuration: configuration)
    }

    // MARK: On-screen translation

    enum ScreenTextConsentAnswer {
        /// 允许并开启: screenshots may be uploaded from now on.
        case allowScreenshots
        /// 只发文字: switch the setting to text only; nothing of the picture is uploaded.
        case textOnly
    }

    /// The toggle. Switching it on asks first when screenshots would be sent
    /// and the person has not agreed to that yet; it then stays off until
    /// `answerScreenTextConsent`.
    func setScreenText(_ isOn: Bool, settings: AppSettings) {
        guard isOn else {
            options.screenText = false
            return
        }
        if settings.screenTextJudgement == .textWithScreenshots, !settings.screenTextScreenshotConsentAccepted {
            isAskingScreenTextConsent = true
        } else {
            options.screenText = true
        }
    }

    /// Switches the toggle on and returns the settings to store with the answer.
    /// (Cancel answers nothing: the toggle stays off and no setting changes.)
    func answerScreenTextConsent(_ answer: ScreenTextConsentAnswer, settings: AppSettings) -> AppSettings {
        var updated = settings
        switch answer {
        case .allowScreenshots:
            updated.screenTextScreenshotConsentAccepted = true
        case .textOnly:
            updated.screenTextJudgement = .textOnly
        }
        isAskingScreenTextConsent = false
        options.screenText = true
        return updated
    }

    /// The options changed, so an earlier warning may not apply.
    func clearTranslationProblem() {
        translationProblem = nil
        recognitionProblem = false
    }

    /// Only what is wrong whatever the video: a service that is not filled
    /// in. Whether Apple Translation has the language pair depends on the
    /// video's language, which is known only after the link is read, so that
    /// is still reported by the run.
    static func translationSetupProblem(in settings: AppSettings) -> String? {
        let readiness = settings.translationReadiness(
            context: settings.makeTranslationContext(sourceLanguage: nil)
        )
        let blocking = readiness.issues.filter { $0.kind == .needsConfiguration }
        guard !blocking.isEmpty else { return nil }
        return blocking.map(\.message).joined(separator: " ")
    }
}

extension ViewModel {
    /// Stores the answer to the screenshot question at once (settings.json
    /// only, never the credential store), so the next task already runs with it.
    func storeScreenTextConsent(_ updated: AppSettings) {
        var stored = settings
        stored.screenTextJudgement = updated.screenTextJudgement
        stored.screenTextScreenshotConsentAccepted = updated.screenTextScreenshotConsentAccepted
        do {
            try persistLaunchSettings(stored)
            settings = stored
        } catch {
            // The popover sits on the main window; Settings may well be closed.
            DiagnosticLog.shared.error("settings save failed: \(error.localizedDescription)", category: "settings")
            showMainWindowWarning?(CoreL10n.t(L.Settings.saveFailed))
        }
    }
}

// MARK: Links being read

/// Links waiting to be read, being read, or that could not be read. They are
/// read one at a time through the existing new-download path; a link that
/// starts becomes a library item and leaves this list, one that fails stays
/// here with its reason until it is retried or removed.
///
/// With a `PendingAddStore` the links also survive a quit: every link still
/// here is kept in `pending-adds.json` and is read again after the next
/// launch (see `restorePending`). A failure is not kept, only its link, so a
/// link that had failed is simply tried again.
@MainActor
@Observable
final class AddQueue {
    struct Entry: Identifiable, Equatable {
        enum State: Equatable {
            case waiting
            /// Waiting for yt-dlp and deno to be prepared before the link is read.
            case preparingComponents
            case resolving
            /// The read failed in a way an update can fix; the components are being updated.
            case updatingComponents
            case failed(NewDownloadIssue)
        }

        let id: UUID
        let link: String
        let configuration: QueuedProcessingConfiguration
        let addedAt: Date
        var state: State
        /// Reads that ended because something else took over the reader.
        var interruptions = 0
        /// A component repair already ran for this link, so a second failure stays a failure.
        var componentRepairUsed = false
        /// The component versions when this link was last read, to tell whether a component
        /// changed meanwhile (for example the daily check updated it during the read).
        var componentVersions: [ManagedComponentID: String] = [:]

        /// Link reads have no elapsed fraction; waiting links are not working.
        var toolbarTask: ToolbarTaskBadge.Lane? {
            switch state {
            case .waiting: .waiting
            case .preparingComponents, .resolving, .updatingComponents: .working(nil)
            case .failed: nil
            }
        }

        /// Why the link could not be read, or nil while it waits or is read.
        var failure: NewDownloadIssue? {
            if case .failed(let issue) = state { return issue }
            return nil
        }
    }

    typealias Submit = @MainActor (String, QueuedProcessingConfiguration) async -> NewDownloadResult

    private(set) var entries: [Entry] = [] {
        didSet { savePending() }
    }

    @ObservationIgnored private let submit: Submit
    /// Where the links are kept across a quit. nil: in memory only.
    @ObservationIgnored private let pending: PendingAddStore?
    /// What the file holds, so only a change to the links is written.
    @ObservationIgnored private var savedRequests: [PendingAddStore.Request] = []
    @ObservationIgnored private var hasRestoredPending = false
    /// The links from the last run are back, so an add no longer reads the file.
    var isRestored: Bool { hasRestoredPending }
    @ObservationIgnored private var pendingIsReadOnly = false
    @ObservationIgnored private let isBusy: @MainActor () -> Bool
    @ObservationIgnored private let cancelCurrent: @MainActor () -> Void
    @ObservationIgnored private var runner: Task<Void, Never>?
    /// App-managed yt-dlp and deno. nil: links are read without preparing or repairing them.
    @ObservationIgnored let components: ComponentService?
    /// True while a link is being read. The reader also writes a summary
    /// notice; the window drops it, because the result is shown here.
    @ObservationIgnored private(set) var isReading = false
    /// The video of a link is already in the library or downloading.
    @ObservationIgnored var reportDuplicate: (@MainActor (Int) -> Void)?
    /// A read finished, whatever its outcome except being interrupted.
    @ObservationIgnored var didSettle: (@MainActor (NewDownloadResult) -> Void)?
    /// Pending cards the person selected. They are not videos, so they stay
    /// out of the library's selection.
    var selected: Set<UUID> = []

    init(
        submit: @escaping Submit,
        isBusy: @escaping @MainActor () -> Bool,
        cancelCurrent: @escaping @MainActor () -> Void,
        components: ComponentService? = nil,
        pending: PendingAddStore? = nil
    ) {
        self.submit = submit
        self.isBusy = isBusy
        self.cancelCurrent = cancelCurrent
        self.components = components
        self.pending = pending
    }

    /// Creating a queue reads nothing and starts nothing: SwiftUI may build
    /// several and keep one. The kept one is told to `restorePending`.
    convenience init(model: ViewModel, pending: PendingAddStore? = nil) {
        self.init(
            submit: { [weak model] link, configuration in
                guard let model else { return NewDownloadResult(wasCancelled: true) }
                let result = await model.startNewDownloads(from: link, configuration: configuration)
                // Its summary would repeat, in a second place, what the card
                // shows. Only that summary is cleared, not a notice another
                // action left meanwhile.
                if model.enqueueNotice == ViewModel.batchSummary(for: result) { model.enqueueNotice = nil }
                return result
            },
            isBusy: { [weak model] in model?.isParsing ?? false },
            cancelCurrent: { [weak model] in model?.cancelParse() },
            components: model.components.isEnabled ? model.components : nil,
            pending: pending
        )
    }

    /// Brings back the links that were still here when the app last quit and
    /// goes on reading them. Does it once; later calls change nothing.
    /// `ownsFile` false: another running copy of the app has the file, so this
    /// one neither reads nor writes it and keeps its links in memory.
    func restorePending(ownsFile: Bool = true) {
        guard !hasRestoredPending else { return }
        hasRestoredPending = true
        guard ownsFile else {
            pendingIsReadOnly = true
            return
        }
        guard let pending else { return }
        let contents = pending.load()
        pendingIsReadOnly = contents.isReadOnly
        savedRequests = contents.requests
        var known = Set(entries.map(\.link))
        let restored = contents.requests.filter { known.insert($0.link).inserted }.map { request in
            Entry(
                id: request.id, link: request.link, configuration: request.configuration.queued,
                addedAt: request.addedAt, state: .waiting
            )
        }
        guard !restored.isEmpty else { return }
        entries.append(contentsOf: restored)
        startReading()
    }

    /// Keeps the file in step with the links. A link leaves it when it has
    /// become a library item or the person removed it; how far a read got is
    /// not kept, so most changes to `entries` write nothing.
    private func savePending() {
        guard let pending, hasRestoredPending, !pendingIsReadOnly else { return }
        let requests = entries.map {
            PendingAddStore.Request(
                id: $0.id, link: $0.link, addedAt: $0.addedAt,
                configuration: PendingAddStore.Configuration($0.configuration)
            )
        }
        guard requests != savedRequests else { return }
        do {
            try pending.save(requests)
            savedRequests = requests
        } catch {
            DiagnosticLog.shared.error(
                "\(PendingAddStore.fileName) could not be written: \(error.localizedDescription)", category: "add"
            )
        }
    }

    enum Admission: Equatable { case added, retried, alreadyQueued, pendingResolution }

    struct ActiveIntake {
        var links: Set<String> = []
        var includesUntrackedJobs = false
    }

    /// Reports intake, not download success. A matching live job can only be
    /// identified by the original link, not by what the downloader resolved.
    @discardableResult
    func add(
        _ links: [String], configuration: QueuedProcessingConfiguration, now: Date = Date(),
        active: ActiveIntake = ActiveIntake()
    ) -> [(link: String, admission: Admission)] {
        // Links from the last run come first, so adding never writes over them.
        restorePending()
        let result: [(link: String, admission: Admission)] = links.map { link in
            if active.links.contains(link) { return (link, .alreadyQueued) }
            var admission = Admission.added
            if let index = entries.firstIndex(where: { $0.link == link }) {
                // Already waiting or being read: once is enough. A failed one
                // is tried again with the new choice.
                guard case .failed = entries[index].state else { return (link, .alreadyQueued) }
                entries.remove(at: index)
                admission = .retried
            }
            entries.insert(
                Entry(id: UUID(), link: link, configuration: configuration, addedAt: now, state: .waiting),
                at: 0
            )
            return (link, active.includesUntrackedJobs ? .pendingResolution : admission)
        }
        startReading()
        return result
    }

    func entry(_ id: UUID) -> Entry? { entries.first { $0.id == id } }

    /// Links waiting, being read or waiting for components: the task popover
    /// lists them, whatever the window shows.
    var inFlight: [Entry] { entries.filter { $0.failure == nil } }

    /// Links that could not be read: Needs Attention lists them.
    var failedCount: Int { entries.count - inFlight.count }

    func contains(_ id: UUID) -> Bool { entries.contains { $0.id == id } }

    func retry(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }), case .failed = entries[index].state else { return }
        entries[index].state = .waiting
        entries[index].interruptions = 0
        startReading()
    }

    /// The fix action for cards whose download components the app can fix: shows
    /// 「正在更新下载组件…」 on them, runs the repair, and reads them again once. The person
    /// asked for it, so "already the latest" retries too (the component may have been updated
    /// meanwhile, after the failed read); only a failed repair or one the environment
    /// overrides keeps the cards' failure and fix action. Returns whether the cards were retried.
    @discardableResult
    func repairComponents(_ ids: [UUID], repair: DownloadComponentRepair) async -> Bool {
        guard let components, repair.isAutomatic else { return false }
        var failures: [UUID: NewDownloadIssue] = [:]
        for id in ids {
            guard let index = entries.firstIndex(where: { $0.id == id }),
                  case .failed(let issue) = entries[index].state else { continue }
            failures[id] = issue
            entries[index].state = .updatingComponents
            entries[index].componentRepairUsed = true
        }
        guard !failures.isEmpty else { return false }
        let retries = await components.repairOutcome(repair).allowsRequestedRetry
        for (id, issue) in failures {
            guard let index = entries.firstIndex(where: { $0.id == id }),
                  entries[index].state == .updatingComponents else { continue }
            entries[index].state = retries ? .waiting : .failed(issue)
            entries[index].interruptions = 0
        }
        if retries { startReading() }
        return retries
    }

    /// Tries these failed links again, for example once the sign-in or the
    /// components they waited for are fixed. Links no longer failed are left.
    func retry(_ ids: [UUID]) {
        for id in ids { retry(id) }
    }

    func remove(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let wasReading = entries[index].state == .resolving
        entries.remove(at: index)
        selected.remove(id)
        if wasReading { cancelCurrent() }
    }

    /// Finishes when nothing is waiting any more. For tests.
    func waitUntilIdle() async {
        while let runner { await runner.value }
    }

    private func startReading() {
        guard runner == nil else { return }
        runner = Task { [weak self] in
            await self?.readAll()
            self?.runner = nil
        }
    }

    private func readAll() async {
        while let next = entries.last(where: { $0.state == .waiting }) {
            // The old window or a retry elsewhere may be reading; wait rather
            // than be turned away as busy.
            while isBusy() {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let index = entries.firstIndex(where: { $0.id == next.id }),
                  entries[index].state == .waiting else { continue }
            if let components, !components.isPrepared {
                entries[index].state = .preparingComponents
                do {
                    try await components.prepareForDownload()
                } catch {
                    // No managed copy and nothing to fall back on: the existing
                    // missing-components failure, with its cause and the install fix. Every
                    // link still waiting fails the same way instead of each preparing in turn.
                    let cause = (error as? ComponentPreparationFailed)?.shownReason
                    for index in entries.indices
                    where entries[index].id == next.id
                        ? entries[index].state == .preparingComponents
                        : entries[index].state == .waiting {
                        entries[index].state = .failed(
                            Self.componentsMissingIssue(for: entries[index].link, preparationFailure: cause)
                        )
                    }
                    continue
                }
                guard let index = entries.firstIndex(where: { $0.id == next.id }),
                      entries[index].state == .preparingComponents else { continue }
                entries[index].state = .waiting
            }
            guard let index = entries.firstIndex(where: { $0.id == next.id }),
                  entries[index].state == .waiting else { continue }
            entries[index].state = .resolving
            entries[index].componentVersions = components?.versionStamp ?? [:]
            isReading = true
            let result = await submit(next.link, next.configuration)
            isReading = false
            if await repairedComponents(for: next.id, after: result) { continue }
            settle(next.id, with: result)
        }
    }

    /// After a read failed because a download component is outdated or missing: updates the
    /// components and puts the card back in line if anything changed, or if a component's
    /// version differs from the one the failed read used (updated meanwhile). Once per card.
    private func repairedComponents(for id: UUID, after result: NewDownloadResult) async -> Bool {
        guard let components,
              !result.wasCancelled,
              let index = entries.firstIndex(where: { $0.id == id }),
              !entries[index].componentRepairUsed,
              let issue = result.issues.first(where: \.keepsLink),
              let repair = DownloadComponentRepair.repair(for: issue, ffmpegMissing: { components.isMergingFFmpegMissing() }),
              repair.isAutomatic else {
            return false
        }
        entries[index].componentRepairUsed = true
        entries[index].state = .updatingComponents
        let readWith = entries[index].componentVersions
        let outcome = await components.repairOutcome(repair)
        guard let index = entries.firstIndex(where: { $0.id == id }),
              entries[index].state == .updatingComponents else {
            // Removed while the components were updated.
            return true
        }
        let changedMeanwhile = outcome == .unchanged && !readWith.isEmpty && readWith != components.versionStamp
        guard outcome == .changed || changedMeanwhile else {
            entries[index].state = .resolving
            return false
        }
        entries[index].state = .waiting
        return true
    }

    /// The existing "components need to be installed" failure. After a failed preparation it
    /// carries the cause as its detail and is typed, so its fix installs yt-dlp and deno
    /// instead of opening the ffmpeg sheet.
    static func componentsMissingIssue(for link: String, preparationFailure cause: String? = nil) -> NewDownloadIssue {
        NewDownloadIssue(
            url: link,
            host: LinkFailureClassifier.displayHost(for: link),
            reason: CoreL10n.t(L.Download.failureComponentsNeeded),
            detail: cause.flatMap { $0.isEmpty ? nil : $0 },
            kind: .componentMissing,
            recovery: .components,
            keepsLink: true,
            componentProblem: .preparation
        )
    }

    private func settle(_ id: UUID, with result: NewDownloadResult) {
        // Removed while it was read.
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        if result.wasCancelled {
            entries[index].interruptions += 1
            entries[index].state = entries[index].interruptions > 1
                ? .failed(Self.interruptedIssue(for: entries[index].link))
                : .waiting
            return
        }
        if let issue = result.issues.first(where: \.keepsLink) {
            entries[index].state = .failed(issue)
            didSettle?(result)
            return
        }
        // Started, or already there. Anything else it needs is shown on the
        // library item that now exists, or by `didSettle`.
        selected.remove(entries[index].id)
        entries.remove(at: index)
        if result.duplicateCount > 0 { reportDuplicate?(result.duplicateCount) }
        didSettle?(result)
    }

    /// What the window says once a read settles: notices other actions left
    /// while it ran, and warnings the card cannot show, such as translation
    /// not being ready for this video. The read's own summary is dropped.
    static func notice(after result: NewDownloadResult, held: [String]) -> (text: String, isWarning: Bool)? {
        let summary = ViewModel.batchSummary(for: result)
        let others = held.filter { $0 != summary }
        let warnings = result.issues.filter { !$0.keepsLink && !$0.reason.isEmpty }.map(\.reason)
        let parts = others + warnings
        guard !parts.isEmpty else { return nil }
        return (parts.joined(separator: " · "), !warnings.isEmpty)
    }

    private static func interruptedIssue(for link: String) -> NewDownloadIssue {
        NewDownloadIssue(
            url: link,
            host: LinkFailureClassifier.displayHost(for: link),
            reason: CoreL10n.t(L.Download.failureBusy),
            kind: .other,
            recovery: .retry,
            keepsLink: true
        )
    }
}

// MARK: Cards

extension AddQueue {
    /// The links as grid cards, newest first, in the filters where they
    /// belong: being read with the running tasks, failed with those that need
    /// attention. A search hides them.
    func cards(
        in destination: LibraryWorkspaceModel.SidebarDestination,
        searching search: String,
        localizer: Localizer
    ) -> [ItemCard] {
        guard search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let componentActivity = components?.activity
        return entries.compactMap { entry -> ItemCard? in
            let failed: Bool
            if case .failed = entry.state { failed = true } else { failed = false }
            switch destination {
            case .home, .all: break
            case .active: guard !failed else { return nil }
            case .needsAttention: guard failed else { return nil }
            case .completed, .pinned, .tag: return nil
            }
            return Self.card(for: entry, localizer: localizer, componentActivity: componentActivity)
        }
    }

    func visibleSelection(in cards: [ItemCard]) -> Set<UUID> {
        selected.intersection(cards.map(\.id))
    }

    static func card(
        for entry: Entry,
        localizer: Localizer,
        componentActivity: ComponentService.Activity? = nil
    ) -> ItemCard {
        let status: LibraryStatusLine
        var activity: ItemCard.Activity?
        var failure: Failure?
        switch entry.state {
        case .waiting:
            // The same wait as a task's for a free slot, in the same words.
            status = LibraryStatusLine(text: localizer.t(L.Library.waitingForSlot), symbol: "clock", tone: .normal)
        case .resolving:
            status = LibraryStatusLine(text: localizer.t(L.Add.resolving), symbol: "link", tone: .active)
            activity = ItemCard.Activity(progress: nil, isPaused: false, detail: "")
        case .preparingComponents, .updatingComponents:
            let purpose: ComponentService.Activity.Purpose = entry.state == .preparingComponents ? .preparing : .updating
            var shown = ComponentService.Activity(purpose: purpose, component: nil, fraction: nil)
            if let componentActivity, componentActivity.purpose == purpose { shown = componentActivity }
            let line = shown.line(localizer)
            status = LibraryStatusLine(text: line, symbol: "shippingbox", tone: .active)
            activity = ItemCard.Activity(progress: shown.fraction, isPaused: false, detail: line, compactDetail: line)
        case .failed(let issue):
            status = LibraryStatusLine(text: issue.reason, symbol: "exclamationmark.triangle.fill", tone: .warning)
            failure = Failure(
                kind: Failure.kind(
                    state: .failed, attention: nil, linkFailure: issue.kind, failure: issue.failure?.kind
                ) ?? .other,
                message: issue.reason,
                action: nil
            )
        }
        let title: String
        if case .failed(let issue) = entry.state, let known = issue.title, !known.isEmpty {
            title = known
        } else {
            title = shortLink(entry.link)
        }
        return ItemCard(
            id: entry.id,
            title: title,
            coverURL: nil,
            status: status,
            activity: activity,
            failure: failure,
            isPinned: false,
            site: LinkFailureClassifier.displayHost(for: entry.link),
            addedAt: entry.addedAt,
            link: entry.link,
            linkDetail: entry.failure?.detail
        )
    }

    /// A link as a card's title: without `https://` and `www.`, which every link
    /// has. The whole link stays in the tooltip and in Copy Link.
    static func shortLink(_ link: String) -> String {
        var short = link.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://"] where short.lowercased().hasPrefix(prefix) {
            short.removeFirst(prefix.count)
            break
        }
        if short.lowercased().hasPrefix("www.") { short.removeFirst(4) }
        return short.isEmpty ? link : short
    }
}

// MARK: Browse model

extension BrowseModel {
    /// The links being added come before the library's own cards.
    func cards(adding adds: [ItemCard]) -> [ItemCard] {
        adds.isEmpty ? cards : adds + cards
    }
}
