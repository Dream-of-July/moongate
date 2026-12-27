import AppKit
import Combine
import Foundation
import MoongateCore
import MoongateStream
import SwiftUI

/// Keeps durable queue writes keyed to structural state rather than progress.
/// The same signature may arrive hundreds of times while a downloader reports
/// progress; preserving the first scheduled write prevents those ticks from
/// starving the state transition that makes interrupted-task recovery honest.
struct QueueDurableSynchronizationGate<Signature: Equatable> {
    private(set) var lastScheduledQueueSignatures: [UUID: Signature] = [:]

    mutating func shouldSchedule(_ signatures: [UUID: Signature]) -> Bool {
        guard signatures != lastScheduledQueueSignatures else { return false }
        lastScheduledQueueSignatures = signatures
        return true
    }

    mutating func invalidateAfterFailure() {
        lastScheduledQueueSignatures = [:]
    }
}

/// Files the person located by hand in this session, by library version. A
/// task that stays in the queue still names the old path, and saving its state
/// again must not undo the repair.
struct RelinkedArtifacts {
    private var replacements: [UUID: [String: LibraryArtifact]] = [:]

    mutating func record(_ original: LibraryArtifact, as replacement: LibraryArtifact, versionID: UUID) {
        // The same file may have been located before and moved once more.
        var paths = (replacements[versionID] ?? [:]).mapValues {
            $0.relativePath == original.relativePath ? replacement : $0
        }
        paths[original.relativePath] = replacement
        replacements[versionID] = paths
    }

    /// A file that is back at its old path, for example after a retry, is
    /// used again.
    func applied(
        to artifacts: [LibraryArtifact],
        versionID: UUID,
        isMissing: (LibraryArtifact) -> Bool
    ) -> [LibraryArtifact] {
        guard let paths = replacements[versionID] else { return artifacts }
        return artifacts.map { artifact in
            guard let replacement = paths[artifact.relativePath], isMissing(artifact) else { return artifact }
            return replacement
        }
    }
}

/// File menu commands the library carries out itself.
extension AppWorkspaceCommand {
    static let findVideosOnDiskRequested = Notification.Name("com.moongate.workspace.findVideosOnDiskRequested")
    static let restoreFromBackupRequested = Notification.Name("com.moongate.workspace.restoreFromBackupRequested")
    static let libraryCommands: [Notification.Name] = [findVideosOnDiskRequested, restoreFromBackupRequested]
    /// Set before the notification is posted, so a request survives a main
    /// window or a library that is still opening.
    @MainActor static var pendingLibraryCommand: Notification.Name?
}

/// UI-facing coordinator for the durable library. It intentionally persists a
/// narrow `LibraryItem` projection instead of serialising QueueItem/AppSettings
/// snapshots, which can contain credentials and runtime-only controls.
@MainActor
final class LibraryWorkspaceModel: ObservableObject {
    enum ReprocessCreationResult: Equatable {
        case success
        case failure(String)
    }

    enum SidebarDestination: Hashable {
        /// The home page: shelves over the whole library (behind `HomeSwitch`).
        case home
        case all
        case active
        case needsAttention
        case completed
        case pinned
        case tag(String)

        var libraryFilter: LibraryFilter {
            switch self {
            case .home, .all: .all
            case .active: .active
            case .needsAttention: .needsAttention
            case .completed: .completed
            case .pinned: .pinned
            case .tag(let name): .tag(name)
            }
        }
    }

    /// Processing belongs in a short-lived task sheet, never in the persistent
    /// information inspector. Keeping the selected ID with the presentation
    /// makes row/context-menu actions deterministic even when selection changes
    /// while the sheet is animating in.
    enum ProcessingSheet: Identifiable {
        case queued(UUID)
        case reprocess(UUID)

        var itemID: UUID {
            switch self {
            case .queued(let id), .reprocess(let id): id
            }
        }

        var id: String {
            switch self {
            case .queued(let id): "queued-\(id.uuidString)"
            case .reprocess(let id): "reprocess-\(id.uuidString)"
            }
        }
    }

    /// A deferred task can remain editable when its selected local or cloud
    /// recognizer is unavailable. Keep the recovery destination typed here so
    /// the workspace never presents a button that merely looks actionable.
    enum QueuedReadinessRecovery: Equatable, Sendable {
        case localSpeech
        case cloudASR

        var actionTitle: String {
            switch self {
            case .localSpeech: CoreL10n.t(L.Library.setUpLocalRecognition)
            case .cloudASR: CoreL10n.t(L.Library.setUpCloudRecognition)
            }
        }
    }

    struct LiveQueueDetails: Equatable {
        let queueID: UUID
        let speedText: String?
        let remainingSeconds: Double?
        let remainingIsApproximate: Bool
        let isEstimatingRemaining: Bool
        /// Paused by the person. The pipeline state stays what it was.
        let isPaused: Bool
        /// Started, but still waiting for a free download slot.
        let isWaitingForSlot: Bool
        /// A paused attempt requested Resume but has not reacquired its slot.
        var isWaitingForResumeSlot = false
        /// The foreground is parked with no independently visible conversion phase.
        var isWaitingForStageSlot = false
        /// The foreground joined a conversion still taking back its slot.
        var isWaitingForJoinedConversionSlot = false
        /// One sanitized line that explains a failure. It lives in memory
        /// only and never contains query strings, credentials or full paths.
        let failureReason: String?
        let failureKind: LinkFailureKind?
        /// The classified cause, when the code that failed knew it. `failureKind` comes from it.
        var classifiedFailure: MoongateCore.Failure? = nil
        /// Queue diagnostics remain private to the queue implementation. The
        /// workspace only needs this typed recovery state to show a stable,
        /// localized explanation for a queued item that cannot start yet.
        let queuedReadiness: QueuedReadinessRecovery?
        /// Set while the task waits for download components to be prepared or updated.
        var componentActivity: ComponentService.Activity? = nil
        /// What the on-screen text step (画面翻译) says it is doing right now, such as
        /// preparing the recogniser on first use. nil in every other phase.
        var phaseStatus: String? = nil
        /// The task is working but cannot say how far it is, such as while the system
        /// prepares its text-recognition model on first use. Bars then animate instead of
        /// standing still at the last value; the recorded progress itself is unchanged.
        var isProgressIndeterminate: Bool = false
        /// What the on-screen text step left behind on a task that finished fine:
        /// why it did not complete, or that only text was sent. One sanitized line,
        /// in memory only.
        var screenTextNote: String? = nil
        /// The target language of the video's own subtitle the person has not chosen
        /// about yet (use it, or translate with AI). nil: nothing to ask.
        var platformSubtitleQuestion: String? = nil
        /// How far the 2K/4K playback conversion is while it runs behind another step.
        /// nil while none does (the conversion in front shows as the stage itself).
        var backgroundConversionFraction: Double? = nil
        /// The paid step a task resumed after a force quit waits before, until the
        /// person says yes. nil for every other task.
        var awaitingPaidConfirmation: JobRecord.PaidStage? = nil
    }

    /// Whether the bars should animate rather than show a fraction. Only the on-screen
    /// text step needs it: before its first frame is read, the system may spend a minute
    /// or more preparing its recognition model (or the task waits for the step's slot),
    /// and the phase reports no fraction yet. Once reading reports progress, or the
    /// person pauses the task, the bar shows the fraction again. Other phases are
    /// unchanged.
    static func progressIsIndeterminate(
        stage: QueueManager.ItemStage,
        phase: QueueProgressPhase?,
        phaseProgress: Double?,
        isPaused: Bool
    ) -> Bool {
        guard case .translating = stage, phase == .screenText, !isPaused else { return false }
        return phaseProgress == nil
    }

    /// A parked step only counts as moving while its independent conversion works.
    nonisolated static func toolbarStageSlotWait(
        foregroundParked: Bool, backgroundConversionIsWorking: Bool
    ) -> Bool {
        foregroundParked && !backgroundConversionIsWorking
    }

    /// The live details the workspace shows for one queue item.
    static func liveDetails(for item: QueueManager.QueueItem) -> LiveQueueDetails {
        LiveQueueDetails(QueueLibrarySnapshot(item, artifacts: []))
    }

    /// The single non-modal feedback channel of the workspace. It dismisses
    /// itself.
    struct Toast: Identifiable, Equatable {
        enum Style: Equatable {
            case info
            case warning

            /// A warning can run to three lines and asks for something, so it
            /// stays twice as long as plain news.
            var duration: Duration { self == .warning ? .seconds(8) : .seconds(4) }
        }

        let id: UUID
        let message: String
        let style: Style

        init(message: String, style: Style = .info) {
            id = UUID()
            self.message = message
            self.style = style
        }
    }

    /// Why the saved library cannot be used. While this is set nothing is
    /// written; downloads of this session are shown from memory only.
    enum AccessProblem: Equatable {
        case newerVersion
        case unreadable
    }

    /// What is known about the selected item's files on disk. It is computed
    /// when the selection or the durable record changes, never while a task
    /// merely reports progress.
    struct FileStatus: Equatable {
        /// The video the built-in player opens, whether or not it is still
        /// there: the clean original when there is one (see
        /// `ReprocessWorkspace.playbackVideo`), else the burned result.
        var videoURL: URL?
        var videoExists = false
        /// The played picture already carries subtitles, so soft subtitles stay off.
        var videoHasBurnedSubtitles = false
        var embeddedPlayback = EmbeddedPlayback.unavailable
        /// Apps offered when the built-in player cannot show the picture.
        var externalPlayers: [ExternalPlayer] = []
        /// An existing file that Finder can reveal.
        var revealURL: URL?
        var hasMissingArtifact = false
    }

    /// The one action that moves an item forward in its current state.
    enum ItemAction: Equatable {
        case start
        case fixRecognition(QueuedReadinessRecovery)
        case pause
        case resume
        /// Yes to the paid step a resumed task stopped before; its title names the step.
        case continuePaid(JobRecord.PaidStage)
        case login
        case updateComponents
        case retry
        case restart
        case downloadAgain
        case locateFile
        case prepareLocalRecognition
        case configureCloudRecognition
        case play
        case revealInFinder
    }

    struct PlaybackRequest: Equatable {
        let requestID: UUID
        let itemID: UUID
        /// Play from the start instead of where the video was left.
        let fromBeginning: Bool

        let startSeconds: Double?
        let subtitleMatch: SubtitleSearchMatch?

        init(itemID: UUID, fromBeginning: Bool = false, startSeconds: Double? = nil, subtitleMatch: SubtitleSearchMatch? = nil) {
            self.startSeconds = startSeconds
            self.subtitleMatch = subtitleMatch
            requestID = UUID()
            self.itemID = itemID
            self.fromBeginning = fromBeginning
        }
    }

    /// File metadata is stable while a task merely reports new progress. Cache
    /// it by the structural parts of a queue item so the UI never stats every
    /// result file on each downloader tick.
    private struct QueueArtifactFingerprint: Equatable {
        let paths: [String]
        let subtitleMode: ChineseSubtitleMode
        let stage: QueueManager.ItemStage
    }

    private struct CachedQueueArtifacts {
        let fingerprint: QueueArtifactFingerprint
        let artifacts: [LibraryArtifact]
        let rootPath: String?
    }

    /// The durable subset of a queue snapshot. Queue progress and timestamps
    /// are deliberately omitted: they are drawn from the live overlay and
    /// must never keep cancelling a pending state/configuration write.
    private struct QueueDurableSignature: Equatable {
        private struct Attention: Equatable {
            let kind: ProcessingAttentionKind
            let title: String
            let summary: String
            let primaryAction: ProcessingAttentionAction
            let stage: LibraryProcessingStage
            /// The classified cause without its time, so a new cause is saved
            /// and a repeated one is not.
            let failureCause: MoongateCore.Failure?

            init?(_ attention: ProcessingAttention?) {
                guard let attention else { return nil }
                kind = attention.kind
                title = attention.title
                summary = attention.summary
                primaryAction = attention.primaryAction
                stage = attention.stage
                failureCause = attention.failure?.cause
            }
        }

        let libraryItemID: UUID
        let libraryVersionID: UUID
        let title: String
        let source: LibrarySourceDescriptor?
        let thumbnail: LibrarySourceDescriptor?
        let state: LibraryItemState
        let stage: LibraryProcessingStage
        let actualModels: LibraryActualModels
        let configuration: LibraryProcessingConfiguration
        private let attention: Attention?
        let artifacts: [LibraryArtifact]
        let playbackConversionKeptOriginal: Bool

        init(snapshot: QueueLibrarySnapshot) {
            libraryItemID = snapshot.libraryItemID
            libraryVersionID = snapshot.libraryVersionID
            title = snapshot.title
            source = snapshot.source
            thumbnail = snapshot.thumbnail
            state = snapshot.processing.state
            stage = snapshot.processing.stage
            actualModels = snapshot.processing.actualModels
            configuration = snapshot.processing.configuration
            attention = Attention(snapshot.processing.attention)
            artifacts = snapshot.artifacts
            playbackConversionKeptOriginal = snapshot.playbackConversionKeptOriginal
        }
    }

    @Published private(set) var envelope = LibraryEnvelope() {
        didSet {
            if case .tag(let name) = sidebarDestination,
               oldValue.tags.contains(where: { LibraryTag.isSameName($0.name, name) }),
               !envelope.tags.contains(where: { LibraryTag.isSameName($0.name, name) }) {
                sidebarDestination = .all
            }
            subtitleSearchNeedsPreparation = true
            rebuildProjectionCache()
            clearSelectionIfRemoved()
            refreshSelectedFiles()
        }
    }
    @Published var sidebarDestination: SidebarDestination = .all {
        didSet {
            rebuildProjectionCache()
            clearSelectionIfHiddenByProjection()
        }
    }
    @Published var selectedItemID: UUID? {
        didSet {
            persistExplicitSelection()
            refreshSelectedFiles()
        }
    }
    @Published var searchText = "" {
        didSet {
            rebuildProjectionCache()
            clearSelectionIfHiddenByProjection()
        }
    }
    /// A macOS inspector is opt-in. The system command and toolbar button share
    /// this single binding through SwiftUI's `.inspector(isPresented:)`. The
    /// player window has its own (`PlayerWindowModel.showsInspector`).
    @Published var showInspector = false
    /// The video in the player window; nil while it is closed. Its files are
    /// kept like the selection's, so the player never reads the disk as it
    /// draws, and a file it waits on is examined even when the main window
    /// has selected another video. Set by `PlayerWindowModel`.
    @Published var playerItemID: UUID? {
        didSet {
            if playerItemID != oldValue {
                cancelSubtitlePlayback()
                refreshSelectedFiles()
            }
        }
    }
    /// Bound to the library's search field; the Find command sets it.
    @Published var searchPresented = false
    /// The page the main window shows; the window keeps it current. The
    /// inspector toggle and Find act on what that page shows.
    var page: BrowsePage = .library
    @Published var processingSheet: ProcessingSheet?
    /// A one-way request from a list context-menu action to the AVKit stage.
    /// Its nonce makes repeated explicit plays of the same item distinguishable.
    @Published private(set) var playbackRequest: PlaybackRequest?
    @Published var showRecoverySheet = false
    @Published private(set) var recoveryCandidates: [LibraryRecoveredCandidate] = []
    @Published var showBackupSheet = false
    @Published private(set) var backups: [LibraryBackup] = []
    @Published private(set) var accessProblem: AccessProblem?
    /// The damaged library file that was set aside, until the notice about it
    /// is dismissed. It also comes back after a relaunch.
    @Published private(set) var damagedFileURL: URL?
    /// Videos kept in the library file that this version cannot read.
    @Published private(set) var unreadableItemCount = 0
    @Published private(set) var liveQueueDetails: [UUID: LiveQueueDetails] = [:]
    @Published private(set) var projectedItems: [LibraryProjectedItem] = []
    @Published private(set) var subtitleMatches: [UUID: SubtitleSearchMatch] = [:]
    @Published private(set) var subtitleSearchStatus: SubtitleSearchIndex.Status = .idle
    @Published private(set) var sidebarCounts: [LibraryFilter: Int] = [:]
    @Published private(set) var toast: Toast?
    /// Each failed import remains available until dismissed, even if another
    /// import finishes or a short notice arrives while the details are open.
    @Published private(set) var pendingImportReceipts: [MacImportReceipt] = []
    @Published private(set) var selectedFiles = FileStatus()
    /// The player window's video's files (`playerItemID`).
    @Published private(set) var playerFiles = FileStatus()
    /// False until the saved library has been read, so an empty state is
    /// never shown for a library that is still loading.
    @Published private(set) var isLoaded = false
    /// Burned videos being made afterwards (M3b), mirrored from the queue.
    @Published private(set) var exportJobs: [QueueManager.ExportJob] = []
    /// Items whose subtitle correction is being written (M3c).
    @Published var revisingSubtitleItemIDs: Set<UUID> = []
    /// Items whose subtitle times are being put back on the video's clock: the
    /// subtitle, its documents and the glosses are rewritten, so neither a
    /// burned export nor a screen text edit may start meanwhile.
    @Published var retimingSubtitleItemIDs: Set<UUID> = []
    /// Versions whose subtitle times were checked for the old `--vad` clock drift this session.
    var clockRepairCheckedVersionIDs: Set<UUID> = []

    let appModel: ViewModel
    let store: LibraryStore
    /// `jobs.json`, next to `library.json`: the started, unfinished tasks.
    let jobStore: JobStore
    /// Links being added. Kept here rather than in the window, so the home page,
    /// the task popover, the add sheet on a video's page and the phone share one
    /// queue. Creating it reads nothing; the window calls `restorePending` once.
    let adds: AddQueue
    private var examinedPlayback: [PlaybackFileIdentity: EmbeddedPlayback] = [:]
    private var playbackExaminations: [PlaybackFileIdentity: Task<Void, Never>] = [:]
    private var queueSubscription: AnyCancellable?
    private var notificationSubscriptions = Set<AnyCancellable>()
    private var queueSyncTask: Task<Void, Never>?
    private let noteSaves = NoteSaveQueue()
    private var queueSyncGeneration = 0
    private var artifactSnapshotCache: [UUID: CachedQueueArtifacts] = [:]
    /// The folder of every artifact that is not in the default downloads
    /// folder, by artifact id: library versions with a `rootPath` and the
    /// files of queue tasks (M5). Everything else is in the default folder.
    private var artifactRootPaths: [UUID: String] = [:]
    /// The folder each queue task's files are recorded under, by queue id,
    /// when it is not the default one.
    private var queueRootPaths: [UUID: String] = [:]
    /// Each queue task's recording folder, so a progress tick does not look it up again.
    private var recordingRoots = QueueRecordingRoots()
    /// Queue files by artifact id with their folder, kept until the library lists them.
    private var queueArtifactRootPaths: [UUID: String] = [:]
    private var relinkedArtifacts = RelinkedArtifacts()
    /// Downloads of this session that are only in `envelope`, because the
    /// library file could not be used when they were added.
    private var unsavedItemIDs = Set<UUID>()
    private var reportedDamagedFileURL: URL?
    private var toastDismissTask: Task<Void, Never>?
    /// Saved records whose outdated download components are being updated.
    private var savedComponentRepairs: Set<UUID> = []
    /// An index-only removal must not be resurrected by a still-resident
    /// QueueItem on its next progress update. This is session-scoped because
    /// QueueItem itself is intentionally not restored across app launches.
    private var suppressedQueueLibraryItemIDs = Set<UUID>()
    /// Older versions whose files went to the Trash from the file list. A
    /// finished task of that version still in memory must not add it back.
    var suppressedQueueVersionIDs = Set<UUID>()
    /// High-frequency progress is intentionally independent from the durable
    /// list projection. Rows consult this overlay by ID, so a 30 Hz queue
    /// update never filters or sorts the entire library.
    @Published private(set) var liveProcessing: [UUID: ProcessingSummary] = [:]
    private var pendingLiveProcessing: [UUID: ProcessingSummary] = [:]
    private var pendingLiveQueueDetails: [UUID: LiveQueueDetails] = [:]
    /// Membership used by the last full projection. It stays stable while a
    /// row only receives new progress, speed, ETA, or a stage label.
    private var projectedMembershipSignatures: [UUID: LibraryProjectionMembership] = [:]
    /// Durable membership changes only when the library projection rebuilds.
    /// The live overlay can compare active IDs against this cache without
    /// repeatedly walking the full saved library.
    private var durableMembershipSignatures: [UUID: LibraryProjectionMembership] = [:]
    /// The latest structural queue state that has been scheduled for durable
    /// synchronization. Equal progress snapshots must leave its task alone.
    private var queueSynchronizationGate = QueueDurableSynchronizationGate<QueueDurableSignature>()
    private var liveOverlayRefreshTask: Task<Void, Never>?
    private var lastLiveOverlayRefresh = Date.distantPast
    /// The queue publisher emits immediately during init. Do not let that
    /// first value race the on-disk library load; bootstrap replays the latest
    /// queue state once the durable envelope is ready.
    private var bootstrapFinished = false
    private var restoredExplicitSelection = false
    /// Subtitle text for search, read per item version.
    private let subtitleSearch = SubtitleSearchIndex()
    private var claimedSubtitleRequestID: UUID?
    private var playbackIntentID = UUID()
    /// Preparing checks file metadata. Reuse the snapshot while typing or
    /// receiving matches; refresh on a new search, a revision or a disk event.
    private var subtitleSearchNeedsPreparation = true
    /// The pending look for videos deleted outside the app.
    private var deletedFilesCheck: Task<Void, Never>?
    /// Uses the same folder watch for deletions and changed subtitle files.
    private lazy var folderWatcher: LibraryFolderWatcher = {
        let watcher = LibraryFolderWatcher { [weak self] in
            self?.checkForDeletedFiles()
        }
        watcher.onFilesWritten = { [weak self] paths in
            guard let self, !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  subtitleSearch.refreshWrittenFiles(paths) else { return }
            rebuildProjectionCache()
            clearSelectionIfHiddenByProjection()
        }
        return watcher
    }()

    init(model: ViewModel, store: LibraryStore = LibraryStore(), jobStore: JobStore? = nil) {
        self.appModel = model
        self.store = store
        let jobStore = jobStore ?? JobStore(directory: store.fileURL.deletingLastPathComponent())
        self.jobStore = jobStore
        adds = AddQueue(model: model, pending: PendingAddStore(directory: jobStore.directory))
        // Writes start once bootstrap has read (and resumed) the last run's records.
        model.queue.runner.jobRecorder = PipelineJobRecorder(store: jobStore, startsRecording: false)
        subtitleSearch.onChange = { [weak self] in
            guard let self, !self.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.rebuildProjectionCache()
            self.clearSelectionIfHiddenByProjection()
        }
        subtitleSearch.onStatusChange = { [weak self] in self?.refreshSubtitleSearchStatus() }

        queueSubscription = model.queue.$items
            .sink { [weak self] items in
                self?.receiveQueue(items)
            }
        model.queue.$exportJobs
            .sink { [weak self] jobs in
                guard let self, self.exportJobs != jobs else { return }
                self.exportJobs = jobs
                self.rebuildProjectionCache()
            }
            .store(in: &notificationSubscriptions)
        NotificationCenter.default.publisher(for: AppWorkspaceCommand.searchRequested)
            .sink { [weak self] _ in self?.presentSearch() }
            .store(in: &notificationSubscriptions)
        NotificationCenter.default.publisher(for: AppWorkspaceCommand.startAllRequested)
            .sink { [weak self] _ in self?.startAllWaitingTasks() }
            .store(in: &notificationSubscriptions)
        for command in AppWorkspaceCommand.libraryCommands {
            NotificationCenter.default.publisher(for: command)
                .sink { [weak self] _ in self?.runPendingLibraryCommand() }
                .store(in: &notificationSubscriptions)
        }
        // A command chosen while a sheet was up runs once the sheet is gone.
        NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.runPendingLibraryCommand() }
            .store(in: &notificationSubscriptions)
        // Files may have been deleted, or a disk plugged in, while the app was in the background.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshFolderWatch()
                self?.checkForDeletedFiles()
            }
            .store(in: &notificationSubscriptions)

        model.showMainWindowWarning = { [weak self] message in
            self?.showToast(message, style: .warning)
        }
        Task { [weak self] in
            await self?.bootstrap()
        }
    }

    deinit {
        queueSyncTask?.cancel()
        liveOverlayRefreshTask?.cancel()
        toastDismissTask?.cancel()
        deletedFilesCheck?.cancel()
    }

    func sidebarCount(for filter: LibraryFilter) -> Int {
        sidebarCounts[filter] ?? 0
    }

    /// Videos and links still being added, as shown in the active sidebar row.
    var activeCount: Int {
        sidebarCount(for: .active) + adds.inFlight.count
    }

    /// What Needs Attention lists: videos, and links that could not be read,
    /// as Home's count says.
    var needsAttentionCount: Int {
        sidebarCount(for: .needsAttention) + adds.failedCount
    }

    var selectedItem: MoongateCore.LibraryItem? {
        guard let selectedItemID else { return nil }
        return envelope.items.first { $0.id == selectedItemID }
    }

    var selectedProcessing: ProcessingSummary? {
        guard let selectedItem else { return nil }
        return processing(for: selectedItem.id)
    }

    func processing(for itemID: UUID) -> ProcessingSummary? {
        liveProcessing[itemID] ?? libraryItem(id: itemID)?.latestVersion?.processing
    }

    func item(for itemID: UUID) -> MoongateCore.LibraryItem? {
        libraryItem(id: itemID)
    }

    /// Selects the video a completion notification was about. A filter or
    /// search that hides it is cleared; a removed video changes nothing.
    func selectItemFromNotification(_ itemID: UUID) {
        guard libraryItem(id: itemID) != nil else { return }
        // The home page has no selection: the video is shown selected in All.
        if sidebarDestination == .home || !projectedItems.contains(where: { $0.id == itemID }) {
            sidebarDestination = .all
            searchText = ""
        }
        selectedItemID = itemID
    }

    var isLibraryEmpty: Bool { envelope.items.isEmpty }

    var availableTags: [LibraryTag] {
        envelope.tags.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func queueDetails(for itemID: UUID) -> LiveQueueDetails? {
        liveQueueDetails[itemID]
    }

    func queueItem(for itemID: UUID) -> QueueManager.QueueItem? {
        if let queueID = liveQueueDetails[itemID]?.queueID,
           let exact = appModel.queue.items.first(where: { $0.id == queueID }) {
            return exact
        }
        return appModel.queue.items.last(where: { $0.libraryItemID == itemID })
    }

    /// Returns a real settings destination only for a deferred task that has
    /// already failed its recognizer preflight. Ordinary queued work continues
    /// to use the normal Start action.
    func queuedReadinessRecovery(for itemID: UUID) -> QueuedReadinessRecovery? {
        if let typedReadiness = liveQueueDetails[itemID]?.queuedReadiness {
            return typedReadiness
        }
        guard let queueItem = queueItem(for: itemID) else { return nil }
        return Self.queuedReadiness(for: queueItem)
    }

    /// Determines whether a deferred queue item is blocked by an unavailable
    /// recognition capability. It deliberately examines the task's typed
    /// policy, not translated wording in `statusText`.
    static func queuedReadiness(for queueItem: QueueManager.QueueItem) -> QueuedReadinessRecovery? {
        guard queueItem.isDeferredDraft,
              let status = queueItem.statusText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !status.isEmpty else {
            return nil
        }

        if queueItem.request.subtitleSourcePolicy == .cloudASR {
            return .cloudASR
        }

        switch queueItem.request.subtitleSourcePolicy {
        case .forceLocalASR, .preferLocalASR, .compareLocalASR:
            return .localSpeech
        case .autoBest, .preferPlatform, .forcePlatform, .cloudASR, .importedFile:
            return queueItem.request.primarySubtitleTrack?.sourceKind == .localASR
                ? .localSpeech
                : nil
        }
    }

    /// Opens the existing Settings window with the originating queued task
    /// attached. The capability sheet can then update that exact draft instead
    /// of silently applying a fallback only to future downloads.
    func openQueuedReadinessRecovery(for itemID: UUID) {
        guard let recovery = queuedReadinessRecovery(for: itemID),
              let queueID = queueItem(for: itemID)?.id else { return }
        switch recovery {
        case .localSpeech:
            appModel.openLocalASRSettings(forQueuedTaskID: queueID)
        case .cloudASR:
            appModel.openCloudASRSettings(forQueuedTaskID: queueID)
        }
    }

    /// The action that moves an item forward. A live task answers first; a
    /// saved record falls back to its durable, typed attention and its files.
    func primaryAction(for itemID: UUID) -> ItemAction? {
        if let queueItem = queueItem(for: itemID) {
            switch queueItem.stage {
            case .queued:
                if queueItem.isDeferredDraft {
                    if let recovery = queuedReadinessRecovery(for: itemID) {
                        return .fixRecognition(recovery)
                    }
                    return .start
                }
                return queueItem.isPaused ? .resume : .pause
            case .downloading, .translating, .burning:
                return queueItem.isPaused ? .resume : .pause
            case .cancelling:
                return nil
            case .failed:
                // Waiting for the subtitle choice: the inspector's two buttons are the way on.
                if queueItem.awaitingSubtitleSourceChoice { return nil }
                return failedTaskAction(for: itemID, queueItem: queueItem)
            case .cancelled:
                return .retry
            case .done:
                if queueItem.partialFailure,
                   let action = attentionAction(for: itemID, hasLiveTask: true) {
                    return action
                }
                return fileAction(for: itemID)
            }
        }
        // A saved video whose subtitles did not finish is still a video:
        // playing it comes first, and Reprocess stays in the menu.
        if let saved = processing(for: itemID), saved.state == .partialSuccess,
           saved.attention == nil || saved.attention?.resolvedPrimaryAction == .retry,
           fileStatus(for: itemID).videoExists {
            return .play
        }
        if let action = attentionAction(for: itemID, hasLiveTask: false) {
            return action
        }
        if processing(for: itemID)?.state == .cancelled {
            return .downloadAgain
        }
        if isOrphanedQueuedRecord(itemID) {
            return .downloadAgain
        }
        return fileAction(for: itemID)
    }

    /// The queue lives in memory only, so a record saved as queued in an
    /// earlier session has no task behind it. It cannot be started, edited or
    /// cancelled; it can only be downloaded again.
    func isOrphanedQueuedRecord(_ itemID: UUID) -> Bool {
        processing(for: itemID)?.state == .queued && queueItem(for: itemID) == nil
    }

    /// The kind a live task's failure shows: sign-in when the queue asks for it, else the
    /// classified failure. A failure without one (a stall, a subtitle step after the
    /// download) is `.other`; its reason text is shown, never re-classified.
    static func liveFailureKind(needsLogin: Bool, failure: MoongateCore.Failure?) -> LinkFailureKind {
        if needsLogin { return .loginRequired }
        return failure?.kind.linkFailureKind ?? .other
    }

    private func failedTaskAction(for itemID: UUID, queueItem: QueueManager.QueueItem) -> ItemAction {
        // Resumed after a force quit and stopped before a paid stage: the button says yes.
        if let stage = queueItem.awaitingPaidConfirmation {
            return .continuePaid(stage)
        }
        if queueItem.needsLogin != nil {
            return .login
        }
        if let action = attentionAction(for: itemID, hasLiveTask: true), action != .retry {
            return action
        }
        switch liveQueueDetails[itemID]?.failureKind {
        case .componentMissing, .componentOutdated:
            return .updateComponents
        case .loginRequired, .network, .unsupported, .other, .none:
            return .retry
        }
    }

    private func attentionAction(for itemID: UUID, hasLiveTask: Bool) -> ItemAction? {
        guard let attention = processing(for: itemID)?.attention else { return nil }
        return Self.attentionAction(
            attention,
            hasLiveTask: hasLiveTask,
            supportsRestart: libraryItem(id: itemID)?.source?.supportsRestart == true,
            canRedoMissingSteps: { self.savedPartialRetry(for: itemID) != nil }
        )
    }

    /// What a record's typed attention asks for. `hasLiveTask`: a queue task is behind it;
    /// otherwise the saved record is all that is left (after a restart).
    /// `canRedoMissingSteps` is asked only for a saved record that needs a retry.
    static func attentionAction(
        _ attention: ProcessingAttention,
        hasLiveTask: Bool,
        supportsRestart: Bool,
        canRedoMissingSteps: () -> Bool
    ) -> ItemAction {
        switch attention.resolvedPrimaryAction {
        case .login:
            // A saved record has no task waiting for the sign-in. Opening New
            // Download with its link lets that flow sign in and continue.
            if hasLiveTask { return .login }
            return supportsRestart ? .downloadAgain : .login
        case .locateFile:
            return .locateFile
        case .prepareLocalRecognition:
            return .prepareLocalRecognition
        case .configureCloudRecognition:
            return .configureCloudRecognition
        case .restart:
            return supportsRestart ? .restart : .downloadAgain
        case .retry, .review:
            if hasLiveTask { return .retry }
            return savedRetryAction(
                canRedoMissingSteps: canRedoMissingSteps(),
                failure: attention.currentFailure
            )
        }
    }

    /// What Retry means for a saved record whose task is gone. A video that
    /// is still on disk only needs its missing subtitle steps run again;
    /// otherwise the link is opened in New Download. Outdated download components
    /// would fail that again, so they are updated first, as for a live task; once
    /// they are, the same action without the failure runs (`updateComponentsThenRetry`).
    nonisolated static func savedRetryAction(
        canRedoMissingSteps: Bool, failure: MoongateCore.Failure? = nil
    ) -> ItemAction {
        if failure?.kind == .componentOutdated { return .updateComponents }
        return canRedoMissingSteps ? .retry : .downloadAgain
    }

    /// The processing record the library keeps for a queue task as it is now.
    static func recordedProcessing(for item: QueueManager.QueueItem, at date: Date = Date()) -> ProcessingSummary {
        QueueLibrarySnapshot.processingSummary(for: item, updatedAt: date)
    }

    /// Records queue tasks into `library` the way a queue sync does, without their
    /// files (which a sync reads from disk). For checking what a version keeps.
    static func record(_ items: [QueueManager.QueueItem], into library: inout LibraryEnvelope) {
        apply(items.map { QueueLibrarySnapshot($0, artifacts: []) }, to: &library)
    }

    /// What is checked about a task that failed or ended partly finished, so that
    /// the record's reason does not depend on the wording of its status sentence:
    /// whether the video it kept is gone, and whether the recognition it still
    /// needed (no subtitle came out) cannot run. The readiness checks are only
    /// asked when recognition was part of the task and left nothing.
    nonisolated static func stopFacts(
        resultFiles: [URL],
        usesLocalRecognition: Bool,
        usesCloudRecognition: Bool,
        fileExists: (URL) -> Bool,
        canRecognizeLocally: () -> Bool,
        canRecognizeInCloud: () -> Bool
    ) -> ProcessingStopFacts {
        let videos = resultFiles.filter { PipelineRunner.videoExtensions.contains($0.pathExtension.lowercased()) }
        var facts = ProcessingStopFacts(videoIsMissing: !videos.isEmpty && !videos.contains(where: fileExists))
        let hasSubtitle = resultFiles.contains { ["srt", "vtt"].contains($0.pathExtension.lowercased()) }
        guard !hasSubtitle else { return facts }
        if usesLocalRecognition, !canRecognizeLocally() {
            facts.unavailableRecognition = .local
        } else if usesCloudRecognition, !canRecognizeInCloud() {
            facts.unavailableRecognition = .cloud
        }
        return facts
    }

    /// The retry of a partly finished item from its own files (see
    /// `ReprocessPlanner.partialRetry`). A live task retries itself.
    func savedPartialRetry(for itemID: UUID) -> PartialRetry? {
        guard queueItem(for: itemID) == nil, let item = libraryItem(id: itemID) else { return nil }
        return Self.savedPartialRetry(for: item) { [self] artifact in
            absoluteURL(for: artifact).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        }
    }

    nonisolated static func savedPartialRetry(
        for item: MoongateCore.LibraryItem,
        exists: (LibraryArtifact) -> Bool
    ) -> PartialRetry? {
        guard let version = item.latestVersion else { return nil }
        return ReprocessPlanner.partialRetry(of: version, exists: exists)
    }

    private func fileAction(for itemID: UUID) -> ItemAction? {
        let files = fileStatus(for: itemID)
        if files.videoExists {
            return .play
        }
        if files.hasMissingArtifact {
            return .locateFile
        }
        if files.revealURL != nil {
            return .revealInFinder
        }
        return nil
    }

    func perform(_ action: ItemAction, itemID: UUID) {
        switch action {
        case .start:
            guard let queueItem = queueItem(for: itemID), queueItem.isDeferredDraft else { return }
            _ = appModel.startQueuedTask(id: queueItem.id)
        case .fixRecognition:
            openQueuedReadinessRecovery(for: itemID)
        case .pause:
            pauseTask(for: itemID)
        case .resume, .continuePaid:
            // Resuming a task that waits before a paid step is the yes to it
            // (`PipelineRunner.resume`).
            resumeTask(for: itemID)
        case .login:
            openLogin(for: itemID)
        case .updateComponents:
            // yt-dlp / deno: the task is retried and updates the components first.
            // ffmpeg (from Homebrew): the component sheet.
            // A saved record (after a restart): the app updates them, then retries.
            // Without component management the sheet is the only fix.
            if let queueItem = queueItem(for: itemID) {
                appModel.repairComponents(forQueueItem: queueItem.id)
            } else if appModel.components.isEnabled {
                updateComponentsThenRetry(itemID: itemID)
            } else {
                appModel.showDependencySetup = true
            }
        case .retry:
            recoverQueueTask(for: itemID)
        case .restart:
            restartInterruptedTask(for: itemID)
        case .downloadAgain:
            downloadAgain(itemID: itemID)
        case .locateFile:
            locateMissingArtifact(for: itemID)
        case .prepareLocalRecognition:
            appModel.openLocalASRSettings()
        case .configureCloudRecognition:
            appModel.openCloudASRSettings()
        case .play:
            play(itemID: itemID)
        case .revealInFinder:
            revealInFinder(itemID: itemID)
        }
    }

    private func openLogin(for itemID: UUID) {
        if let prompt = queueItem(for: itemID)?.needsLogin {
            appModel.openLoginForQueueItem(site: prompt.site, loginURL: prompt.loginURL)
            return
        }
        if let source = libraryItem(id: itemID)?.source,
           let url = URL(string: source.urlString),
           let host = url.host {
            appModel.openLoginForQueueItem(site: host, loginURL: url)
            return
        }
        appModel.openSettings(paneID: "servicesAccounts")
    }

    /// A saved record (no queue task, after a restart) that failed on outdated download
    /// components: updates them, then runs what Retry means for it without that failure,
    /// so New Download opens with the link (or the missing steps run again). One update
    /// per video at a time; a repeated click while it runs does nothing.
    private func updateComponentsThenRetry(itemID: UUID) {
        guard !savedComponentRepairs.contains(itemID) else { return }
        let failure = processing(for: itemID)?.attention?.currentFailure
        savedComponentRepairs.insert(itemID)
        showToast(CoreL10n.t(L.Components.updating))
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.savedComponentRepairs.remove(itemID) }
            await self.appModel.repairComponents(after: failure) { [weak self] in
                guard let self else { return }
                let retry = Self.savedRetryAction(
                    canRedoMissingSteps: self.savedPartialRetry(for: itemID) != nil
                )
                self.perform(retry, itemID: itemID)
            }
        }
    }

    /// Opens New Download with the saved link filled in. Nothing starts until
    /// the person confirms in that sheet.
    private func downloadAgain(itemID: UUID) {
        if let source = libraryItem(id: itemID)?.source, source.supportsRestart {
            appModel.presentNewDownload(prefilledWith: source.urlString)
        } else {
            requestNewDownload()
        }
    }

    func requestNewDownload() {
        NotificationCenter.default.post(name: AppWorkspaceCommand.newDownloadRequested, object: nil)
    }

    /// Plays in the built-in player when it can show the video. A container it
    /// does not open goes to the default app. A picture this Mac cannot decode
    /// would fail there as well, so the detail explains and offers other apps.
    /// `explainsInPlace`: the caller shows that explanation itself.
    /// `fromBeginning`: the built-in player starts at 0, not where it was left.
    func play(itemID: UUID, explainsInPlace: Bool = false, fromBeginning: Bool = false, at seconds: Double? = nil) {
        cancelSubtitlePlayback()
        let intentID = UUID()
        playbackIntentID = intentID
        playVideo(itemID: itemID, explainsInPlace: explainsInPlace, fromBeginning: fromBeginning, at: seconds,
                  intentID: intentID)
    }

    private func playVideo(itemID: UUID, explainsInPlace: Bool, fromBeginning: Bool, at seconds: Double?, intentID: UUID) {
        let files = fileStatus(for: itemID)
        guard let url = files.videoURL, files.videoExists else {
            showToast(CoreL10n.t(L.Library.embeddedPlaybackUnavailable), style: .warning)
            return
        }
        // The player window shows the video (`PlayerWindowModel`); the main
        // window's selection stays as it is.
        switch files.embeddedPlayback {
        case .supported, .softwareDecodable:
            playbackRequest = PlaybackRequest(itemID: itemID, fromBeginning: fromBeginning, startSeconds: seconds)
        case .undecodable:
            guard !explainsInPlace else { return }
            showToast(CoreL10n.t(L.Library.pictureUndecodable), style: .warning)
        case .checking:
            Task {
                await examinePlayback(of: url)
                // The person may have moved on; a file that keeps changing is
                // not worth chasing either.
                guard playerItemID == itemID, playbackIntentID == intentID else { return }
                // Still checking is fine only when the file changed: the clean
                // original could not play here and the next video is examined.
                let now = fileStatus(for: itemID)
                if now.embeddedPlayback == .checking, now.videoURL == url { return }
                playVideo(itemID: itemID, explainsInPlace: explainsInPlace, fromBeginning: fromBeginning, at: seconds,
                          intentID: intentID)
            }
        case .unavailable:
            // The full page offers the default app itself; a file found
            // unplayable only after a check must not open another app on top.
            guard !explainsInPlace else { return }
            NSWorkspace.shared.open(url)
        }
    }

    func openVideo(itemID: UUID, with player: ExternalPlayer) {
        guard let url = fileStatus(for: itemID).videoURL else { return }
        NSWorkspace.shared.open(
            [url], withApplicationAt: player.url, configuration: NSWorkspace.OpenConfiguration()
        )
    }

    // MARK: - Files on disk

    func fileStatus(for itemID: UUID) -> FileStatus {
        if itemID == selectedItemID { return selectedFiles }
        if itemID == playerItemID { return playerFiles }
        return computeFileStatus(for: itemID)
    }

    /// Re-reads the files of the selected item and of the player window's.
    /// Call it when the selection, the player's video or the saved record
    /// changes, or when the app becomes active again.
    func refreshSelectedFiles() {
        let next = selectedItemID.map { computeFileStatus(for: $0) } ?? FileStatus()
        if next != selectedFiles {
            selectedFiles = next
        }
        let player = playerItemID.map { $0 == selectedItemID ? next : computeFileStatus(for: $0) } ?? FileStatus()
        if player != playerFiles {
            playerFiles = player
        }
        for status in [next, player] where status.embeddedPlayback == .checking {
            if let url = status.videoURL { Task { await examinePlayback(of: url) } }
        }
    }

    /// Examines each state of a file once, then updates the selection.
    private func examinePlayback(of url: URL) async {
        let identity = PlaybackFileIdentity(url)
        guard examinedPlayback[identity] == nil else { return }
        if let running = playbackExaminations[identity] {
            await running.value
            return
        }
        let examination = Task {
            examinedPlayback[identity] = await EmbeddedPlayback.examine(url)
            playbackExaminations[identity] = nil
            refreshSelectedFiles()
        }
        playbackExaminations[identity] = examination
        await examination.value
    }

    /// The file the built-in player opens: the clean original, so soft
    /// subtitles never sit on top of burned ones. A clean file this Mac cannot
    /// play here (checked once per file) gives way to the next video; when none
    /// plays here, the item's main result is used, as before, so another app
    /// opens the copy that carries the subtitles. A file the system decodes
    /// comes before one the app has to draw itself (TV4).
    private func playbackChoice(for version: LibraryVersion) -> (PlaybackVideoChoice, URL)? {
        let candidates = ReprocessWorkspace.playbackVideoCandidates(from: version)
            .compactMap { choice in absoluteURL(for: choice.artifact).map { (choice, $0) } }
        guard !candidates.isEmpty else { return nil }
        let onDisk = candidates.filter { FileManager.default.fileExists(atPath: $0.1.path) }
        guard !onDisk.isEmpty else { return candidates.first }
        let examined = onDisk.map { ($0, examinedPlayback[PlaybackFileIdentity($0.1)]) }
        if let playable = Self.preferredPlaybackCandidate(examined) {
            return playable
        }
        let mainResult = version.artifacts.first { $0.role == .video || $0.role == .renderedVideo }
        return onDisk.first { $0.0.artifact.id == mainResult?.id } ?? onDisk.first
    }

    /// The first candidate that plays here through the system, or that may
    /// (still unknown); else the first the app draws itself; nil when none plays.
    nonisolated static func preferredPlaybackCandidate<Candidate>(
        _ candidates: [(Candidate, EmbeddedPlayback?)]
    ) -> Candidate? {
        if let system = candidates.first(where: { _, playback in
            switch playback {
            case .unavailable?, .undecodable?, .softwareDecodable?: return false
            case .supported?, .checking?, nil: return true
            }
        }) {
            return system.0
        }
        return candidates.first { $0.1?.decodesInSoftware == true }?.0
    }

    /// The app could not draw this file after all: this Mac decodes it too
    /// slowly, or the decoder gave up. It is treated as one the system cannot
    /// decode, so the page shows the conversion, or the apps that can open it,
    /// until the file changes or the app is opened again.
    func softwarePlaybackFailed(_ identity: PlaybackFileIdentity) {
        guard case .softwareDecodable(let codec)? = examinedPlayback[identity] else { return }
        examinedPlayback[identity] = .undecodable(codec: codec)
        // The player reads the status of an item that may be neither the
        // selected one nor, for a moment, its own.
        objectWillChange.send()
        refreshSelectedFiles()
    }

    private func computeFileStatus(for itemID: UUID) -> FileStatus {
        var status = FileStatus()
        if let item = libraryItem(id: itemID), item.onlinePlayback == true, item.versions.isEmpty,
           let source = item.source, let url = StreamLink.parse(source.urlString) {
            status.videoURL = url
            status.videoExists = true
            status.embeddedPlayback = .supported
            return status
        }
        guard let version = libraryItem(id: itemID)?.latestVersion, !version.artifacts.isEmpty else {
            return status
        }
        let artifacts = version.artifacts

        if let (choice, url) = playbackChoice(for: version) {
            status.videoURL = url
            status.videoExists = FileManager.default.fileExists(atPath: url.path)
            status.videoHasBurnedSubtitles = choice.hasBurnedSubtitles
            // The file decides, not its extension (see `EmbeddedPlayback.examine`).
            if status.videoExists {
                status.embeddedPlayback = examinedPlayback[PlaybackFileIdentity(url)] ?? .checking
            }
            if case .undecodable = status.embeddedPlayback {
                status.externalPlayers = ExternalPlayer.available(for: url)
            }
        }
        // Reveal and drag keep pointing at the item's main result (the burned
        // video when there is one), as before playback chose the clean file.
        if let result = artifacts.first(where: { $0.role == .video || $0.role == .renderedVideo }),
           let url = absoluteURL(for: result),
           FileManager.default.fileExists(atPath: url.path) {
            status.revealURL = url
        }
        for artifact in artifacts {
            guard let url = absoluteURL(for: artifact),
                  FileManager.default.fileExists(atPath: url.path) else {
                status.hasMissingArtifact = true
                continue
            }
            if status.revealURL == nil {
                status.revealURL = url
            }
        }
        return status
    }

    // MARK: - Feedback

    /// Shows one short, non-modal notice that goes away by itself after a
    /// few seconds. A newer notice replaces it.
    func showToast(_ message: String, style: Toast.Style = .info) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let next = Toast(message: trimmed, style: style)
        toast = next
        Self.announce(trimmed, style: style)
        toastDismissTask?.cancel()
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: style.duration)
            guard !Task.isCancelled, let self else { return }
            if self.toast?.id == next.id {
                self.toast = nil
            }
        }
    }

    func presentImportReceipt(_ receipt: MacImportReceipt) {
        // The banner follows the newest result. An open sheet holds its own
        // receipt, so its content never changes underneath the reader.
        pendingImportReceipts.insert(receipt, at: 0)
        Self.announce(
            CoreL10n.t(L.Import.newReceiptAnnouncement, receipt.summary(language: CoreL10n.language)),
            style: .info
        )
    }

    func dismissImportReceipt(_ id: MacImportReceipt.ID) {
        pendingImportReceipts.removeAll { $0.id == id }
    }

    /// The notice never takes the keyboard focus, so VoiceOver has to be told.
    /// A warning gets high priority, so a closing menu or sheet does not cut
    /// it off; plain news waits its turn.
    private static func announce(_ message: String, style: Toast.Style) {
        var announcement = AttributedString(message)
        announcement.accessibilitySpeechAnnouncementPriority = style == .warning ? .high : .default
        AccessibilityNotification.Announcement(announcement).post()
    }

    func dismissToast() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        toast = nil
    }

    /// The notice's close button.
    func closeToast() {
        dismissToast()
    }

    /// Presents a standard Finder picker for the particular artifact reported
    /// as missing. A repair never persists an arbitrary location: the core
    /// relinker accepts only a file still inside the managed downloads folder.
    func locateMissingArtifact(for itemID: UUID) {
        guard missingArtifactLocation(for: itemID) != nil else {
            showToast(CoreL10n.t(L.Library.noMissingArtifact), style: .warning)
            return
        }

        let panel = NSOpenPanel()
        panel.title = CoreL10n.t(L.Library.locateFileTitle)
        panel.message = CoreL10n.t(L.Library.locateFileDetail)
        panel.prompt = CoreL10n.t(L.Library.chooseFile)
        panel.directoryURL = libraryItem(id: itemID)?.latestVersion?.root(default: ViewModel.appDownloadsDirectory)
            ?? ViewModel.appDownloadsDirectory
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let selectedURL = panel.url else { return }
            Task { @MainActor [weak self] in
                self?.relinkMissingArtifact(for: itemID, selectedURL: selectedURL)
            }
        }
        // A sheet on the main window, as the import panel is; dark like every
        // panel of the app (12-16 D2).
        if let window = NSApp.mainWindow ?? NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private func missingArtifactLocation(for itemID: UUID) -> (versionIndex: Int, artifactIndex: Int)? {
        guard let item = libraryItem(id: itemID),
              let latestVersion = item.latestVersion,
              let versionIndex = item.versions.firstIndex(where: { $0.id == latestVersion.id }) else {
            return nil
        }
        let artifacts = item.versions[versionIndex].artifacts
        guard let artifactIndex = artifacts.firstIndex(where: isFileMissing) else {
            return nil
        }
        return (versionIndex, artifactIndex)
    }

    private func isFileMissing(_ artifact: LibraryArtifact) -> Bool {
        guard let url = absoluteURL(for: artifact) else { return true }
        return !FileManager.default.fileExists(atPath: url.path)
    }

    private func relinkMissingArtifact(for itemID: UUID, selectedURL: URL) {
        guard libraryAcceptsChanges() else { return }
        guard FileManager.default.fileExists(atPath: selectedURL.path),
              let item = libraryItem(id: itemID),
              let location = missingArtifactLocation(for: itemID) else {
            showToast(CoreL10n.t(L.Library.selectedFileUnavailable), style: .warning)
            return
        }

        let versionID = item.versions[location.versionIndex].id
        let original = item.versions[location.versionIndex].artifacts[location.artifactIndex]
        let attributes = try? FileManager.default.attributesOfItem(atPath: selectedURL.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value
        let modifiedAt = attributes?[.modificationDate] as? Date

        do {
            let replacement = try LibraryArtifactRelinker.replacement(
                for: original,
                selectedURL: selectedURL,
                managedRootURL: item.versions[location.versionIndex].root(default: ViewModel.appDownloadsDirectory),
                size: size,
                modifiedAt: modifiedAt
            )
            useRelinkedArtifact(replacement, insteadOf: original, versionID: versionID)
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await store.relinkArtifact(original, to: replacement, itemID: itemID, versionID: versionID)
                    try await reloadLibrary()
                    // A queue update that was already on its way may have put
                    // the old path back.
                    replayQueue()
                } catch {
                    libraryOperationFailed(error)
                }
            }
        } catch {
            showToast(CoreL10n.t(L.Library.selectedFileOutsideManagedFolder), style: .warning)
        }
    }

    private func useRelinkedArtifact(
        _ replacement: LibraryArtifact,
        insteadOf original: LibraryArtifact,
        versionID: UUID
    ) {
        relinkedArtifacts.record(original, as: replacement, versionID: versionID)
        for item in appModel.queue.items where item.libraryVersionID == versionID {
            guard let cached = artifactSnapshotCache[item.id] else { continue }
            artifactSnapshotCache[item.id] = CachedQueueArtifacts(
                fingerprint: cached.fingerprint,
                artifacts: relinkedArtifacts.applied(
                    to: cached.artifacts,
                    versionID: versionID,
                    isMissing: isFileMissing
                ),
                rootPath: cached.rootPath
            )
        }
    }

    /// Tasks that are not moving until someone says so: not started yet, or paused.
    var hasWaitingTasks: Bool {
        appModel.queue.items.contains { item in
            item.isDeferredDraft || (item.isPaused && item.stage != .cancelling)
        }
    }

    /// Starts everything that has not started and resumes everything paused.
    @discardableResult
    func startAllWaitingTasks() -> Int {
        var count = appModel.startAllQueuedTasks()
        let pausedIDs = appModel.queue.items
            .filter { $0.isPaused && $0.stage != .cancelling }
            .map(\.id)
        for id in pausedIDs where appModel.queue.resume(id) {
            count += 1
        }
        return count
    }

    func pauseTask(for itemID: UUID) {
        guard let queueItem = queueItem(for: itemID) else { return }
        _ = appModel.queue.pause(queueItem.id)
    }

    func resumeTask(for itemID: UUID) {
        guard let queueItem = queueItem(for: itemID) else { return }
        _ = appModel.queue.resume(queueItem.id)
    }

    /// Stops a task that is waiting or running. Files that already exist stay.
    func cancelTask(for itemID: UUID) {
        if let job = exportJob(for: itemID) {
            appModel.queue.cancelExport(id: job.id)
            return
        }
        guard let queueItem = queueItem(for: itemID) else { return }
        appModel.queue.cancel(queueItem.id)
    }

    /// Move to Trash waits while a task or an export still works on the
    /// video: the person cancels first, so deleting never stops a download
    /// behind their back. A record saved as queued in an earlier session has
    /// no task behind it and can go.
    func canMoveToTrash(itemID: UUID) -> Bool {
        // Nor while its subtitle times are being put back on the video's clock.
        !canCancelTask(for: itemID) && processing(for: itemID)?.state.isRunning != true
            && !retimingSubtitleItemIDs.contains(itemID)
    }

    /// A failed task whose primary action is a fix (components, recognition,
    /// a missing file) still needs a plain Retry once the fix is done.
    ///
    /// A saved video whose subtitles did not finish plays first (or asks for a
    /// fix first); Retry then runs the missing steps on the video it has.
    func offersSecondaryRetry(for itemID: UUID) -> Bool {
        guard let queueItem = queueItem(for: itemID) else {
            return savedPartialRetry(for: itemID) != nil && primaryAction(for: itemID) != .retry
        }
        // Waiting for the subtitle choice is answered by choosing, not retried. Waiting
        // for a yes to a paid step is not broken either: its one button continues.
        guard case .failed = queueItem.stage, queueItem.needsLogin == nil, !queueItem.awaitingSubtitleSourceChoice,
              queueItem.awaitingPaidConfirmation == nil else {
            return false
        }
        return primaryAction(for: itemID) != .retry
    }

    func canCancelTask(for itemID: UUID) -> Bool {
        if exportJob(for: itemID) != nil { return true }
        guard let state = processing(for: itemID)?.state, state.isActive, state != .cancelling else {
            return false
        }
        return queueItem(for: itemID) != nil
    }

    func recoverQueueTask(for itemID: UUID) {
        guard let queueItem = queueItem(for: itemID) else {
            retryMissingSteps(for: itemID)
            return
        }
        switch queueItem.stage {
        case .queued:
            guard queueItem.isDeferredDraft else { return }
            _ = appModel.startQueuedTask(id: queueItem.id)
        case .failed:
            if let prompt = queueItem.needsLogin {
                appModel.openLoginForQueueItem(site: prompt.site, loginURL: prompt.loginURL)
            } else {
                appModel.queue.retry(queueItem.id)
            }
        case .cancelled:
            appModel.queue.retry(queueItem.id)
        case .done:
            if queueItem.partialFailure {
                appModel.queue.retry(queueItem.id)
            }
        case .cancelling, .downloading, .translating, .burning:
            break
        }
    }

    /// The main window's inspector. The player window's is its own
    /// (`PlayerWindowModel.toggleInspector`).
    func toggleInspector() {
        showInspector.toggle()
    }

    /// The video's information in the main window's inspector. From the
    /// player window it opens there instead (`BrowseModel.run`).
    func showInformation(for itemID: UUID? = nil) {
        // The home page has no inspector: the video's information is in All.
        if sidebarDestination == .home, page == .library { sidebarDestination = .all }
        if let itemID {
            selectedItemID = itemID
        }
        showInspector = true
    }

    func showQueuedOptions(for itemID: UUID) {
        selectedItemID = itemID
        guard processing(for: itemID)?.state.isQueued == true, !isOrphanedQueuedRecord(itemID) else { return }
        processingSheet = .queued(itemID)
    }

    func showReprocessOptions(for itemID: UUID) {
        selectedItemID = itemID
        guard processing(for: itemID)?.state.isRunning != true else { return }
        processingSheet = .reprocess(itemID)
    }

    func dismissProcessingSheet() {
        processingSheet = nil
    }

    func revealInFinder(itemID: UUID) {
        guard let url = revealableArtifactURL(itemID: itemID) else {
            showToast(CoreL10n.t(L.Library.revealFileUnavailable), style: .warning)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func revealableArtifactURL(itemID: UUID) -> URL? {
        guard let item = libraryItem(id: itemID),
              let artifact = item.latestVersion?.artifacts.first(where: {
                  $0.role == .video || $0.role == .renderedVideo
              }) ?? item.latestVersion?.artifacts.first,
              let url = absoluteURL(for: artifact),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    /// The link worth copying. While the task is still in memory this is the
    /// exact link that was pasted. A saved record keeps only a link without
    /// its query, so it is offered only when that still identifies the video.
    func copyableSourceLink(itemID: UUID) -> String? {
        if let live = queueItem(for: itemID)?.request.url,
           let url = URL(string: live),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return live
        }
        guard let source = libraryItem(id: itemID)?.source, source.supportsRestart else {
            return nil
        }
        return source.urlString
    }

    func copySourceLink(itemID: UUID) {
        guard let link = copyableSourceLink(itemID: itemID) else {
            showToast(CoreL10n.t(L.Library.sourceLinkUnavailable), style: .warning)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        showToast(CoreL10n.t(L.Library.linkCopied))
    }

    func consumePlaybackRequest(id: UUID) {
        guard playbackRequest?.requestID == id else { return }
        playbackRequest = nil
    }

    func cancelSubtitlePlayback() {
        if playbackRequest?.subtitleMatch != nil { playbackRequest = nil }
    }

    func canOpenSubtitleMatch(_ match: SubtitleSearchMatch) -> Bool {
        guard subtitleMatchIsCurrent(match) else {
            refreshSubtitleMatches()
            return false
        }
        return true
    }

    func requestSubtitlePlayback(_ match: SubtitleSearchMatch) {
        playbackIntentID = UUID()
        playbackRequest = PlaybackRequest(itemID: match.itemID, startSeconds: match.startSeconds, subtitleMatch: match)
    }

    /// Called when the local player can seek. Claim before returning so a
    /// recreated player view cannot apply the same request a second time.
    func claimSubtitlePlaybackRequest(id: UUID, videoIdentity: PlaybackFileIdentity?) -> Bool {
        guard let request = playbackRequest, request.requestID == id,
              let match = request.subtitleMatch, claimedSubtitleRequestID != id,
              playerItemID == match.itemID else { return false }
        let files = fileStatus(for: match.itemID)
        guard let url = files.videoURL, url.isFileURL, files.videoExists,
              videoIdentity == PlaybackFileIdentity(url) else { return false }
        claimedSubtitleRequestID = id
        let isCurrent = subtitleMatchIsCurrent(match)
        // NativeVideoPlayer can call in a SwiftUI update.
        Task { @MainActor [weak self] in
            self?.consumePlaybackRequest(id: id)
            if !isCurrent { self?.refreshSubtitleMatches() }
        }
        return isCurrent
    }

    private func subtitleMatchIsCurrent(_ match: SubtitleSearchMatch) -> Bool {
        guard subtitleMatches[match.itemID] == match,
              !revisingSubtitleItemIDs.contains(match.itemID), !retimingSubtitleItemIDs.contains(match.itemID),
              let item = libraryItem(id: match.itemID),
              let source = SubtitleSource(item: item, root: ViewModel.appDownloadsDirectory, modificationDate: { _ in nil })
        else { return false }
        return source.searchEdition() == match.edition
    }

    private func refreshSubtitleMatches() {
        subtitleSearchNeedsPreparation = true
        rebuildProjectionCache()
        clearSelectionIfHiddenByProjection()
    }

    func invalidateSubtitleSearchContext() {
        subtitleSearch.search("")
        refreshSubtitleMatches()
    }

    /// Find: moves keyboard focus to the library's search field. In the
    /// player window Find searches its transcript (`PlayerWindowModel.presentSearch`).
    func presentSearch() {
        // A video's page has nothing to search, and no search field.
        guard page != .detail else { return NSSound.beep() }
        guard searchPresented else {
            searchPresented = true
            return
        }
        // Already presented but focus may be elsewhere: present it again.
        searchPresented = false
        Task { @MainActor [weak self] in
            self?.searchPresented = true
        }
    }

    // MARK: - Processing options

    /// The options an item was, or will be, processed with. A sheet copies
    /// this once for the item it was opened for and edits its own copy.
    func configuration(for itemID: UUID) -> LibraryProcessingConfiguration {
        processing(for: itemID)?.configuration
            ?? libraryItem(id: itemID)?.latestVersion?.processing.configuration
            ?? LibraryProcessingConfiguration()
    }

    /// What the app would use when an item's own options leave these open.
    var defaultTargetLanguage: String { appModel.settings.translationTargetLanguage }
    var defaultSubtitleStyle: String { appModel.settings.subtitleStyle.rawValue }
    /// The recognition model new tasks use.
    var currentTranscriptionModelID: String { appModel.settings.localASRModelID }

    /// Saves edited options into a task that has not started yet.
    /// `keepsSourceSubtitle`: "subtitle file" without translation, which the
    /// options alone record the same as no subtitles; nil leaves it as the task had it.
    @discardableResult
    func applyQueuedOptions(
        _ configuration: LibraryProcessingConfiguration, keepsSourceSubtitle: Bool? = nil, itemID: UUID
    ) -> Bool {
        guard let queueItem = queueItem(for: itemID), queueItem.isDeferredDraft else {
            return false
        }
        return appModel.updateQueuedTaskConfiguration(
            id: queueItem.id, configuration: configuration, keepsSourceSubtitle: keepsSourceSubtitle
        )
    }

    func changedFields(
        itemID: UUID,
        draft: LibraryProcessingConfiguration
    ) -> Set<ReprocessChangedField> {
        guard let original = libraryItem(id: itemID)?.latestVersion?.processing.configuration else { return [] }
        return Self.changedFields(original: original, draft: draft)
    }

    nonisolated static func changedFields(
        original: LibraryProcessingConfiguration,
        draft: LibraryProcessingConfiguration
    ) -> Set<ReprocessChangedField> {
        var changes = Set<ReprocessChangedField>()
        if original.subtitleMode != draft.subtitleMode { changes.insert(.subtitleMode) }
        if original.subtitleStyle != draft.subtitleStyle { changes.insert(.subtitleStyle) }
        if original.targetLanguage != draft.targetLanguage { changes.insert(.targetLanguage) }
        if original.translationModel != draft.translationModel { changes.insert(.translationModel) }
        if original.transcriptionModel != draft.transcriptionModel { changes.insert(.transcriptionModel) }
        if original.subtitleSource != draft.subtitleSource { changes.insert(.subtitleSource) }
        // Leaving the video's own subtitle for an AI translation changes only where the
        // translation comes from: the planner translates again, and never recognizes
        // speech again (a recognized source stays as it is).
        if original.translationSource != draft.translationSource { changes.insert(.translationModel) }
        // Translating with or without public lyrics: only the translation runs again.
        if original.lyricsReference != draft.lyricsReference { changes.insert(.translationModel) }
        if original.outputFormat != draft.outputFormat { changes.insert(.outputFormat) }
        if original.quality != draft.quality { changes.insert(.quality) }
        return changes
    }

    func reprocessPlan(itemID: UUID, draft: LibraryProcessingConfiguration) -> ReprocessPlan? {
        let changes = changedFields(itemID: itemID, draft: draft)
        guard let version = libraryItem(id: itemID)?.latestVersion,
              !changes.isEmpty else {
            return nil
        }
        return ReprocessPlanner.plan(for: ReprocessRequest(
            sourceVersionID: version.id,
            changedFields: changes,
            configuration: draft,
            previousConfiguration: version.processing.configuration
        ))
    }

    func reprocessBlockerReason(itemID: UUID, draft: LibraryProcessingConfiguration) -> String? {
        guard let plan = reprocessPlan(itemID: itemID, draft: draft) else { return nil }
        return reprocessBlockerReason(for: plan, itemID: itemID)
    }

    func canCreateReprocess(itemID: UUID, draft: LibraryProcessingConfiguration) -> Bool {
        guard let plan = reprocessPlan(itemID: itemID, draft: draft) else { return false }
        return reprocessBlockerReason(for: plan, itemID: itemID) == nil
    }

    func reprocessBlockerReason(for plan: ReprocessPlan, itemID: UUID) -> String? {
        // A copy made now would carry the old times into the new version.
        guard !retimingSubtitleItemIDs.contains(itemID) else {
            return CoreL10n.t(L.Revisions.retiming)
        }
        guard !plan.steps.isEmpty else {
            return CoreL10n.t(L.Library.reprocessNoChange)
        }
        guard plan.steps.contains(.refreshVideo) else { return nil }
        guard let source = libraryItem(id: itemID)?.source, source.supportsRestart else {
            return CoreL10n.t(L.Library.reprocessRequiresOriginal)
        }
        return nil
    }

    // Pinning, notes and tags describe an item; they are not activity. They
    // leave `updatedAt` alone so editing them never reorders the list.

    func setPinned(_ pinned: Bool, itemID: UUID? = nil) {
        guard let item = libraryItem(id: itemID ?? selectedItemID),
              item.isPinned != pinned,
              libraryAcceptsChanges() else { return }
        saveEdit { try await $0.setPinned(pinned, itemID: item.id) }
    }

    /// Saves a note only when its text really changed, so opening an item
    /// never rewrites it.
    func updateNote(
        _ note: String, itemID: UUID,
        completion: ((String?, Bool) -> Void)? = nil
    ) {
        guard let item = libraryItem(id: itemID), libraryAcceptsChanges() else {
            completion?(nil, false)
            return
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let next: String? = trimmed.isEmpty ? nil : trimmed
        // The published item is only a safe baseline when no earlier note
        // write is pending. Otherwise even its current text may need saving.
        if !noteSaves.hasPending {
            defer { if next == item.note { completion?(item.note, true) } }
            guard next != item.note else { return }
        }
        noteSaves.enqueue { [weak self] in
            guard let self else {
                completion?(nil, false)
                return
            }
            do {
                try await store.setNote(next, itemID: itemID)
                try await reloadLibrary()
                completion?(libraryItem(id: itemID)?.note, true)
            } catch {
                libraryOperationFailed(error)
                completion?(nil, false)
            }
        }
    }

    func addTag(_ rawTag: String, itemID: UUID) {
        guard let item = libraryItem(id: itemID) else { return }
        let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty,
              !item.tags.contains(where: { LibraryTag.isSameName($0, tag) }) else {
            return
        }

        guard libraryAcceptsChanges() else { return }
        saveEdit { try await $0.addTag(tag, itemID: itemID) }
    }

    /// Removes a tag from one item. A tag that no item uses any more also
    /// leaves the sidebar.
    func removeTag(_ tag: String, itemID: UUID) {
        guard libraryItem(id: itemID)?.tags.contains(where: { LibraryTag.isSameName($0, tag) }) == true,
              libraryAcceptsChanges() else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await store.removeTag(tag, itemID: itemID)
                try await reloadLibrary()
            } catch {
                libraryOperationFailed(error)
            }
        }
    }

    /// Removes the records in one write: all of them leave, or, when saving
    /// fails, none does. One write also keeps a large selection from
    /// rewriting the library file once per video. `onlyIf` is asked about
    /// each record as it is stored now; one it turns down stays.
    nonisolated static func removeRecords(
        _ itemIDs: [UUID],
        from store: LibraryStore,
        onlyIf shouldRemove: @escaping @Sendable (MoongateCore.LibraryItem) -> Bool = { _ in true }
    ) async -> (removed: [MoongateCore.LibraryItem], error: Error?) {
        let found = RecordBox()
        do {
            try await store.mutate { library in
                let asked = Set(itemIDs)
                var byID: [UUID: MoongateCore.LibraryItem] = [:]
                for item in library.items where asked.contains(item.id) && byID[item.id] == nil && shouldRemove(item) {
                    byID[item.id] = item
                }
                var seen = Set<UUID>()
                found.items = itemIDs.compactMap { seen.insert($0).inserted ? byID[$0] : nil }
                let leaving = Set(byID.keys)
                library.items.removeAll { leaving.contains($0.id) }
            }
            return (found.items, nil)
        } catch {
            return ([], error)
        }
    }

    /// Carries what `LibraryStore.mutate` found out of its closure.
    private final class RecordBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [MoongateCore.LibraryItem] = []

        var items: [MoongateCore.LibraryItem] {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// The records `removeRecords` turned down, collected inside its closure.
    private final class ChangedRecords: @unchecked Sendable {
        private let lock = NSLock()
        private var ids = Set<UUID>()

        func insert(_ id: UUID) { lock.withLock { _ = ids.insert(id) } }
        func contains(_ id: UUID) -> Bool { lock.withLock { ids.contains(id) } }
    }

    /// Records that are back in the library follow their tasks again. What a
    /// task did in the meantime was seen but not saved, so it is sent again.
    private func resumeQueueUpdates(for itemIDs: [UUID]) {
        suppressedQueueLibraryItemIDs.subtract(itemIDs)
        replayQueue()
    }

    private func replayQueue() {
        queueSynchronizationGate.invalidateAfterFailure()
        receiveQueue(appModel.queue.items)
    }

    /// Listed for this session only, because the library cannot be opened.
    func isUnsaved(_ itemID: UUID) -> Bool {
        accessProblem != nil && unsavedItemIDs.contains(itemID)
    }

    func importRecoveredVideos() {
        let candidates = recoveryCandidates
        Task { [weak self] in
            guard let self else { return }
            do {
                let added = try await store.importRecovered(candidates)
                try await reloadLibrary()
                recoveryCandidates = []
                showRecoverySheet = false
                UserDefaults.standard.set(true, forKey: Self.recoveryScanDefaultsKey)
                // The sheet goes away; without a word nothing would say it worked.
                if added > 0 { showToast(CoreL10n.t(L.Library.recoveryAdded, added)) }
            } catch {
                libraryOperationFailed(error)
            }
        }
    }

    func dismissRecovery() {
        recoveryCandidates = []
        showRecoverySheet = false
        UserDefaults.standard.set(true, forKey: Self.recoveryScanDefaultsKey)
    }

    func absoluteURL(for artifact: LibraryArtifact) -> URL? {
        LibraryFileLocation.url(for: artifact, root: root(of: artifact))
    }

    /// The folder an artifact's path is relative to: its version's folder.
    func root(of artifact: LibraryArtifact) -> URL {
        artifactRootPaths[artifact.id].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? ViewModel.appDownloadsDirectory
    }

    private func rebuildArtifactRoots() {
        var roots: [UUID: String] = [:]
        for item in envelope.items {
            for version in item.versions {
                guard let rootPath = version.rootPath else { continue }
                for artifact in version.artifacts { roots[artifact.id] = rootPath }
            }
        }
        // Queue files not saved yet keep the folder they were recorded with.
        for (id, rootPath) in queueArtifactRootPaths where roots[id] == nil {
            roots[id] = rootPath
        }
        artifactRootPaths = roots
    }

    /// Where the player and search read this item's subtitle from.
    func subtitleSource(for itemID: UUID) -> SubtitleSource? {
        libraryItem(id: itemID).flatMap { SubtitleSource(item: $0, root: ViewModel.appDownloadsDirectory) }
    }

    /// A confirmed phone request waits for both the Trash moves and the
    /// library write, so a failed write can never yield a success receipt.
    func trashFromPhone(
        id: UUID, check: @escaping @Sendable () throws -> Void,
        trash: @escaping @Sendable (URL) throws -> Void
    ) async throws {
        guard let item = libraryItem(id: id), item.onlinePlayback != true || !item.versions.isEmpty else {
            throw PhoneLibraryTrash.Problem.missing
        }
        guard isLoaded, accessProblem == nil, unreadableItemCount == 0 else { throw PhoneLibraryTrash.Problem.unsafe }
        guard !isBusyForDeletedFilesCheck(id) else { throw PhoneLibraryTrash.Problem.busy }
        try check()
        let defaultRoot = ViewModel.appDownloadsDirectory
        let chosenRoot = DownloadsFolder.current(for: appModel.settings)
        suppressedQueueLibraryItemIDs.insert(id)
        do {
            try await store.mutate { library in
                try PhoneLibraryTrash.move(id, in: &library, expected: item, defaultRoot: defaultRoot,
                                           chosenRoot: chosenRoot, check: check, trash: trash)
            }
        } catch {
            suppressedQueueLibraryItemIDs.remove(id)
            queueSynchronizationGate.invalidateAfterFailure()
            throw error
        }
        try await reloadLibrary()
        if selectedItemID == id { selectedItemID = nil }
    }

    /// The one way to delete a video, called only after a confirmation
    /// dialog. Its files that are still there go to the Trash, never deleted,
    /// and its record leaves the library. A video without files (a download
    /// that failed or never ran, or files already deleted by hand) only
    /// loses its record. Folders the files leave empty go too. It cannot be
    /// undone from the app: the files are in the Trash.
    func moveArtifactsToTrash(itemID: UUID? = nil) {
        guard let item = libraryItem(id: itemID ?? selectedItemID) else { return }
        guard canMoveToTrash(itemID: item.id) else {
            showToast(CoreL10n.t(L.Library.waitBeforeTrash), style: .warning)
            return
        }
        // Files never go to the Trash while their record cannot follow.
        guard isUnsaved(item.id) || libraryAcceptsChanges() else { return }
        let existingURLs = trashableFileURLs(for: item.id)
        // Taken before anything moves: a folder is found by the files in it.
        let folders = emptyFolderCandidates(for: [item.id])

        do {
            for url in existingURLs {
                _ = try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        } catch {
            showToast(CoreL10n.t(L.Library.partialTrashFailed), style: .warning)
            return
        }
        EmptyFolderCleanup.removeEmptyFolders(folders)
        suppressedQueueLibraryItemIDs.insert(item.id)
        if isUnsaved(item.id) {
            envelope.items.removeAll { $0.id == item.id }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            var isRemoved = false
            do {
                _ = try await store.remove(itemID: item.id)
                isRemoved = true
                try await reloadLibrary()
                if selectedItemID == item.id {
                    selectedItemID = nil
                }
            } catch {
                // The record is still there, so its tasks are saved again
                // from the next queue change on.
                if !isRemoved {
                    suppressedQueueLibraryItemIDs.remove(item.id)
                    queueSynchronizationGate.invalidateAfterFailure()
                }
                showToast(
                    CoreL10n.t(existingURLs.isEmpty ? L.Library.updateFailed : L.Library.movedToTrashRemoveFailed),
                    style: .warning
                )
            }
        }
    }

    /// Deletes several videos after one confirmation. Every guard of the
    /// single-video path holds: running videos are skipped, nothing moves
    /// while the library cannot follow, only files inside the downloads
    /// folder go, and they go to the Trash, never deleted. Videos without
    /// files only lose their records. The records of every video whose
    /// files all moved leave in one write, and one message says what
    /// happened to all of them.
    func moveArtifactsToTrash(itemIDs: [UUID]) {
        var seen = Set<UUID>()
        let ids = itemIDs.filter { seen.insert($0).inserted && libraryItem(id: $0) != nil }
        if ids.count == 1 {
            moveArtifactsToTrash(itemID: ids[0])
            return
        }
        guard !ids.isEmpty else { return }
        // Files never go to the Trash while their record cannot follow.
        guard ids.allSatisfy({ isUnsaved($0) }) || libraryAcceptsChanges() else { return }
        let plan = Self.trashPlan(
            ids,
            isRunning: { [unowned self] in !canMoveToTrash(itemID: $0) },
            files: { [unowned self] in trashableFileURLs(for: $0) }
        )
        let folders = emptyFolderCandidates(for: plan.targets.map(\.id) + plan.withoutFile)
        let outcome = Self.trashFiles(of: plan.targets) { url in
            _ = try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        let summary = Self.trashSummary(plan: plan, outcome: outcome)
        let style: Toast.Style = plan.running.isEmpty && outcome.failed.isEmpty ? .info : .warning
        let leaving = outcome.moved + plan.withoutFile
        guard !leaving.isEmpty else {
            showToast(summary, style: style)
            return
        }
        // A folder still holding a video whose files did not move stays anyway.
        EmptyFolderCleanup.removeEmptyFolders(folders)
        suppressedQueueLibraryItemIDs.formUnion(leaving)
        let unsaved = Set(leaving.filter { isUnsaved($0) })
        if !unsaved.isEmpty {
            envelope.items.removeAll { unsaved.contains($0.id) }
        }
        let saved = leaving.filter { !unsaved.contains($0) }
        guard !saved.isEmpty else {
            showToast(summary, style: style)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let removal = await Self.removeRecords(saved, from: store)
            if removal.error != nil {
                // The records are still there, so their tasks are saved again
                // from the next queue change on.
                suppressedQueueLibraryItemIDs.subtract(saved)
                queueSynchronizationGate.invalidateAfterFailure()
                showToast(CoreL10n.t(L.Library.movedToTrashRemoveFailed), style: .warning)
                return
            }
            do {
                try await reloadLibrary()
            } catch {
                libraryOperationFailed(error)
                return
            }
            if let selectedItemID, saved.contains(selectedItemID) {
                self.selectedItemID = nil
            }
            showToast(summary, style: style)
        }
    }

    /// The videos a Trash confirmation asks about: those still in the
    /// library, each once.
    func trashRequest(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted && libraryItem(id: $0) != nil }
    }

    /// Whether any of these videos still has a file to move. Without one the
    /// confirmation says that only the record goes.
    func trashRequestHasFiles(_ ids: [UUID]) -> Bool {
        ids.contains { !trashableFileURLs(for: $0).isEmpty }
    }

    /// The files Move to Trash takes from a video: those of every version
    /// that are inside the downloads folder and still there.
    func trashableFileURLs(for itemID: UUID) -> [URL] {
        guard let item = libraryItem(id: itemID) else { return [] }
        let urls = Set(item.versions.flatMap(\.artifacts).compactMap(absoluteURL(for:)))
        return urls
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { $0.path < $1.path }
    }

    /// The folders the videos' files are in, inside the folder each file is
    /// relative to, that may be removed once they are empty.
    private func emptyFolderCandidates(for itemIDs: [UUID]) -> [EmptyFolderCleanup.Folder] {
        var filesByRoot: [URL: [URL]] = [:]
        for itemID in itemIDs {
            for artifact in libraryItem(id: itemID)?.versions.flatMap(\.artifacts) ?? [] {
                guard let url = absoluteURL(for: artifact) else { continue }
                filesByRoot[root(of: artifact).standardizedFileURL, default: []].append(url)
            }
        }
        return filesByRoot.flatMap { EmptyFolderCleanup.candidates(for: $0.value, root: $0.key) }
    }

    /// Which of several videos can be deleted, and how.
    struct TrashPlan: Equatable {
        struct Target: Equatable {
            let id: UUID
            let urls: [URL]
        }

        /// Videos with files to move.
        var targets: [Target] = []
        /// Videos a task or an export still works on; they stay.
        var running: [UUID] = []
        /// Videos without files; only their records go.
        var withoutFile: [UUID] = []
    }

    /// What happened to the files of each target.
    struct TrashOutcome: Equatable {
        var moved: [UUID] = []
        /// At least one of its files could not be moved; its record stays.
        var failed: [UUID] = []
    }

    nonisolated static func trashPlan(
        _ itemIDs: [UUID],
        isRunning: (UUID) -> Bool,
        files: (UUID) -> [URL]
    ) -> TrashPlan {
        var plan = TrashPlan()
        var seen = Set<UUID>()
        for id in itemIDs where seen.insert(id).inserted {
            if isRunning(id) {
                plan.running.append(id)
                continue
            }
            let urls = files(id)
            if urls.isEmpty {
                plan.withoutFile.append(id)
            } else {
                plan.targets.append(TrashPlan.Target(id: id, urls: urls))
            }
        }
        return plan
    }

    /// Moves each target's files with `trash`. A video counts as moved only
    /// when all of its files went.
    nonisolated static func trashFiles(
        of targets: [TrashPlan.Target],
        trash: (URL) throws -> Void
    ) -> TrashOutcome {
        var outcome = TrashOutcome()
        for target in targets {
            do {
                for url in target.urls { try trash(url) }
                outcome.moved.append(target.id)
            } catch {
                outcome.failed.append(target.id)
            }
        }
        return outcome
    }

    /// One message for the whole confirmation: how many moved, how many only
    /// lost their records, how many were skipped and how many failed.
    nonisolated static func trashSummary(plan: TrashPlan, outcome: TrashOutcome) -> String {
        var parts: [String] = []
        if !outcome.moved.isEmpty { parts.append(CoreL10n.t(L.Library.trashMovedCount, outcome.moved.count)) }
        if !plan.withoutFile.isEmpty {
            parts.append(CoreL10n.t(L.Library.trashRemovedWithoutFileCount, plan.withoutFile.count))
        }
        if !plan.running.isEmpty { parts.append(CoreL10n.t(L.Library.trashSkippedRunningCount, plan.running.count)) }
        if !outcome.failed.isEmpty { parts.append(CoreL10n.t(L.Library.trashFailedCount, outcome.failed.count)) }
        return parts.joined(separator: " · ")
    }

    // MARK: Videos deleted outside the app

    /// Looks a moment from now for videos whose files were deleted outside
    /// the app, for example in Finder, and removes their records
    /// (`DeletedVideoCheck` has the rule). A newer request replaces a pending
    /// one, so a burst of file changes leads to one look.
    func checkForDeletedFiles(afterNanoseconds delay: UInt64 = 1_000_000_000) {
        deletedFilesCheck?.cancel()
        deletedFilesCheck = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled, let self else { return }
            self.subtitleSearchNeedsPreparation = true
            if !self.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.rebuildProjectionCache()
                self.clearSelectionIfHiddenByProjection()
            }
            await removeRecordsOfDeletedVideos()
        }
    }

    private func removeRecordsOfDeletedVideos() async {
        // Only an open library that can be saved to loses records.
        guard bootstrapFinished, accessProblem == nil else { return }
        let candidates = DeletedVideoCheck.candidates(
            in: envelope.items,
            isBusy: { [unowned self] in isBusyForDeletedFilesCheck($0) },
            url: { [unowned self] in absoluteURL(for: $0) },
            root: { [unowned self] in root(of: $0) }
        )
        guard !candidates.isEmpty else { return }
        // Existence checks only, off the main thread.
        let gone = await Task.detached(priority: .utility) {
            Set(DeletedVideoCheck.deletedItemIDs(candidates))
        }.value
        // A task may have started, or the library closed, while the disk was looked at.
        guard !gone.isEmpty, !Task.isCancelled, accessProblem == nil else { return }
        var expected: [UUID: Set<String>] = [:]
        for candidate in candidates where gone.contains(candidate.itemID) && !isBusyForDeletedFilesCheck(candidate.itemID) {
            expected[candidate.itemID] = candidate.recordedFiles
        }
        guard !expected.isEmpty else { return }
        let ids = candidates.map(\.itemID).filter { expected[$0] != nil }
        let unchanged = expected
        let changed = ChangedRecords()
        // A finished task still in memory must not bring a record back.
        suppressedQueueLibraryItemIDs.formUnion(ids)
        // Only records that still point at the files that were checked leave.
        let result = await Self.removeRecords(ids, from: store) { item in
            let same = unchanged[item.id] == DeletedVideoCheck.recordedFiles(of: item)
            if !same { changed.insert(item.id) }
            return same
        }
        let removed = Set(result.removed.map(\.id))
        // Records that stayed follow their tasks again. One that had already
        // left (an earlier look removed it) stays suppressed, so a task in
        // memory cannot bring it back.
        let kept = result.error == nil ? ids.filter { changed.contains($0) } : ids.filter { !removed.contains($0) }
        if !kept.isEmpty {
            suppressedQueueLibraryItemIDs.subtract(kept)
            queueSynchronizationGate.invalidateAfterFailure()
        }
        if let error = result.error {
            libraryOperationFailed(error)
            return
        }
        guard !removed.isEmpty else { return }
        do {
            try await reloadLibrary()
        } catch {
            libraryOperationFailed(error)
            return
        }
        if removed.count > 1 {
            showToast(CoreL10n.t(L.Library.deletedVideosRemovedCount, removed.count))
        }
    }

    /// A video something still works on, or that is not saved, is never
    /// removed because its files look gone: a download writes them, an export
    /// or a subtitle correction uses them. A task stopped part way by a quit
    /// may still be moving its files, so it waits for the person too.
    private func isBusyForDeletedFilesCheck(_ itemID: UUID) -> Bool {
        if !canMoveToTrash(itemID: itemID) { return true }
        switch processing(for: itemID)?.state {
        case .queued, .cancelling, .downloading, .transcribing, .translating, .transcoding, .burning, .interrupted:
            return true
        case .completed, .partialSuccess, .needsAttention, .failed, .cancelled, nil:
            break
        }
        if revisingSubtitleItemIDs.contains(itemID) || isUnsaved(itemID) { return true }
        if suppressedQueueLibraryItemIDs.contains(itemID) { return true }
        if let live = queueItem(for: itemID) {
            switch live.stage {
            case .queued, .downloading, .translating, .burning, .cancelling: return true
            case .done, .failed, .cancelled: break
            }
        }
        return false
    }

    /// Watches the download folders the library's videos are in: the default
    /// and the chosen one, and the folder of every version. Folders that are
    /// not there (an unplugged disk) are watched again once the app becomes
    /// active with them back.
    private func refreshFolderWatch() {
        guard bootstrapFinished, accessProblem == nil else {
            folderWatcher.stop()
            return
        }
        let defaultFolder = ViewModel.appDownloadsDirectory
        var folders = DownloadsFolder.libraryFolders(current: appModel.downloadsDirectory, defaultURL: defaultFolder)
            .map { $0.standardizedFileURL.path }
        folders += envelope.items.flatMap(\.versions).compactMap(\.rootPath)
        folderWatcher.watch(Array(Set(folders)).filter(DeletedVideoCheck.isReadableFolder))
    }

    // MARK: The video's own target-language subtitle

    /// The target language to ask about for this item, while its task has not been told
    /// whether to use the video's own subtitle or translate with AI.
    func platformSubtitleQuestion(for itemID: UUID) -> String? {
        liveQueueDetails[itemID]?.platformSubtitleQuestion
    }

    /// Answers the question. A task still downloading reads the answer when it gets to
    /// translating; one that waits for it carries on.
    func choosePlatformSubtitle(_ use: PlatformTargetSubtitleUse, itemID: UUID) {
        guard let queueItem = queueItem(for: itemID) else { return }
        appModel.queue.choosePlatformTargetSubtitle(queueItem.id, use: use)
    }

    /// A finished version whose translation is the video's own subtitle can be translated
    /// with AI instead, as a new version.
    func canRetranslateWithAI(itemID: UUID) -> Bool {
        guard let version = libraryItem(id: itemID)?.latestVersion,
              version.processing.configuration.usesPlatformTranslation else { return false }
        switch version.processing.state {
        case .completed, .partialSuccess: break
        default: return false
        }
        // Not while another task of this video still runs.
        if let live = queueItem(for: itemID) {
            switch live.stage {
            case .queued, .downloading, .translating, .burning, .cancelling: return false
            case .done, .failed, .cancelled: break
            }
        }
        return reprocessPlan(itemID: itemID, draft: retranslationDraft(version)) != nil
    }

    func retranslateWithAI(itemID: UUID) {
        guard let version = libraryItem(id: itemID)?.latestVersion, canRetranslateWithAI(itemID: itemID) else { return }
        let draft = retranslationDraft(version)
        Task { @MainActor in
            if case .failure(let message) = await createReprocessTask(itemID: itemID, configuration: draft) {
                showToast(message, style: .warning)
            }
        }
    }

    private func retranslationDraft(_ version: MoongateCore.LibraryVersion) -> LibraryProcessingConfiguration {
        var draft = version.processing.configuration
        draft.translationSource = nil
        return draft
    }

    /// A finished version whose translation was checked against a song's public lyrics
    /// can be translated again without them, as a new version. Recognition is reused.
    func canRetranslateWithoutLyrics(itemID: UUID) -> Bool {
        guard let version = libraryItem(id: itemID)?.latestVersion,
              version.processing.configuration.usedLyricsReference,
              !retimingSubtitleItemIDs.contains(itemID) else { return false }
        switch version.processing.state {
        case .completed, .partialSuccess: break
        default: return false
        }
        if let live = queueItem(for: itemID) {
            switch live.stage {
            case .queued, .downloading, .translating, .burning, .cancelling: return false
            case .done, .failed, .cancelled: break
            }
        }
        return reprocessPlan(itemID: itemID, draft: Self.withoutLyricsDraft(version.processing.configuration)) != nil
    }

    func retranslateWithoutLyrics(itemID: UUID) {
        guard let version = libraryItem(id: itemID)?.latestVersion, canRetranslateWithoutLyrics(itemID: itemID) else { return }
        let draft = Self.withoutLyricsDraft(version.processing.configuration)
        Task { @MainActor in
            if case .failure(let message) = await createReprocessTask(itemID: itemID, configuration: draft) {
                showToast(message, style: .warning)
            }
        }
    }

    /// The same version asked to leave the lyrics out: only the translation runs again.
    static func withoutLyricsDraft(_ configuration: LibraryProcessingConfiguration) -> LibraryProcessingConfiguration {
        var draft = configuration
        draft.lyricsReference = LibraryProcessingConfiguration.lyricsReferenceOff
        return draft
    }

    /// What the latest version's subtitle document says about the lyrics it was checked
    /// against: which record, how many lines were changed, whether the version may differ.
    /// Read off the main thread; nil when the version used none or the file is unreadable.
    func lyricsReferenceRecord(itemID: UUID) async -> SubtitleDocument.LyricsReference? {
        guard let item = libraryItem(id: itemID),
              item.latestVersion?.processing.configuration.usedLyricsReference == true,
              let source = SubtitleSource(item: item, root: ViewModel.appDownloadsDirectory) else { return nil }
        return await Task.detached(priority: .utility) { source.load()?.lyricsReference }.value
    }

    /// The QueueManager receives a new task/version identity, so this action
    /// cannot overwrite the completed record currently shown in the Inspector.
    /// The caller keeps its Sheet open until the real asynchronous enqueue has
    /// either succeeded or returned an actionable reason.
    func createReprocessTask(
        itemID: UUID,
        configuration: LibraryProcessingConfiguration
    ) async -> ReprocessCreationResult {
        let item: MoongateCore.LibraryItem, plan: ReprocessPlan
        switch await preparedReprocess(itemID: itemID, configuration: configuration) {
        case .failure(let reason): return .failure(reason.message)
        case .success(let prepared): (item, plan) = prepared
        }
        if reprocessNeedsMissingBurner(configuration: configuration, plan: plan) {
            offerComponentSetupAfterClosingProcessingSheet()
            return .failure(CoreL10n.t(L.Download.reprocessDependenciesNeeded))
        }
        do {
            _ = try await appModel.enqueueLibraryReprocess(
                item: item,
                configuration: configuration,
                plan: plan
            )
            return .success
        } catch {
            return .failure(Self.reprocessFailureReason(error))
        }
    }

    /// Why a new pass did not start, in the Mac's language.
    struct ReprocessRefusal: Error, Equatable {
        let message: String
    }

    /// A new pass asked for from the phone (`AppRemoteBridge`): the same
    /// repair, checks and enqueue as `createReprocessTask`, but nothing opens
    /// on the Mac's screen. `check` decides last: it gets the item and the
    /// plan after the repair, in the same main-actor turn as the enqueue, and
    /// throws to start nothing. Other failures come out as `ReprocessRefusal`.
    func createReprocessTaskFromPhone(
        itemID: UUID,
        configuration: LibraryProcessingConfiguration,
        check: (MoongateCore.LibraryItem, ReprocessPlan) throws -> Void
    ) async throws {
        let item: MoongateCore.LibraryItem, plan: ReprocessPlan
        switch await preparedReprocess(itemID: itemID, configuration: configuration) {
        case .failure(let reason): throw reason
        case .success(let prepared): (item, plan) = prepared
        }
        try check(item, plan)
        do {
            _ = try await appModel.enqueueLibraryReprocess(
                item: item,
                configuration: configuration,
                plan: plan
            )
        } catch {
            throw ReprocessRefusal(message: Self.reprocessFailureReason(error))
        }
    }

    /// Puts the subtitle clock right, then works out the pass, or why it
    /// cannot run.
    private func preparedReprocess(
        itemID: UUID,
        configuration: LibraryProcessingConfiguration
    ) async -> Result<(MoongateCore.LibraryItem, ReprocessPlan), ReprocessRefusal> {
        // Subtitles on whisper's shortened clock are put right first, or the new
        // version would translate and burn the old times.
        await repairSubtitleClockBeforeReuse(itemID: itemID)
        guard let item = libraryItem(id: itemID),
              let plan = reprocessPlan(itemID: itemID, draft: configuration),
              reprocessBlockerReason(for: plan, itemID: itemID) == nil else {
            return .failure(ReprocessRefusal(
                message: reprocessBlockerReason(itemID: itemID, draft: configuration)
                    ?? CoreL10n.t(L.Library.cannotCreateReprocess)
            ))
        }
        return .success((item, plan))
    }

    /// An analyze failure's reason is already short, localized and free of paths.
    /// The engine may wrap it in a ClassifiedError; look through it.
    private static func reprocessFailureReason(_ error: Error) -> String {
        if case .analyzeFailed(let reason)? = error.legacyMoongateError {
            return reason
        }
        return CoreL10n.t(L.Library.cannotCreateReprocess)
    }

    /// Retry for a saved item whose video downloaded but whose subtitle steps
    /// failed, once its task is gone (after a restart). It goes through the
    /// reprocess path with the recorded options: the video on disk is reused
    /// and only the missing steps run. As with the retry of a live task, the
    /// click itself is the go-ahead for those steps.
    private func retryMissingSteps(for itemID: UUID) {
        guard !startingPartialRetries.contains(itemID),
              let item = libraryItem(id: itemID),
              let retry = savedPartialRetry(for: itemID) else {
            return
        }
        if reprocessNeedsMissingBurner(configuration: retry.configuration, plan: retry.plan) {
            offerComponentSetupAfterClosingProcessingSheet()
            return
        }
        startingPartialRetries.insert(itemID)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.startingPartialRetries.remove(itemID) }
            await self.repairSubtitleClockBeforeReuse(itemID: itemID)
            // The repair may have updated the record.
            let item = self.libraryItem(id: itemID) ?? item
            do {
                _ = try await self.appModel.enqueueLibraryReprocess(
                    item: item,
                    configuration: retry.configuration,
                    plan: retry.plan
                )
            } catch {
                self.showToast(Self.reprocessFailureReason(error), style: .warning)
            }
        }
    }

    /// Mirrors how `enqueueLibraryReprocess` picks the subtitle mode: burning
    /// in needs the full ffmpeg build. Checked only when the person confirms,
    /// because the check probes the installed tools.
    func reprocessNeedsMissingBurner(
        configuration: LibraryProcessingConfiguration,
        plan: ReprocessPlan
    ) -> Bool {
        let configuredMode = ChineseSubtitleMode(rawValue: configuration.subtitleMode ?? "")
        let needsBurner = configuredMode?.requiresBurner ?? plan.steps.contains(.burn)
        guard needsBurner else { return false }
        return DependencySetup.missing.contains(where: { $0.id == "ffmpeg" })
    }

    /// The component sheet belongs to the main window's sheet router. Close the
    /// options sheet first and ask for components once it has gone, so the two
    /// sheets never compete for the same window.
    private func offerComponentSetupAfterClosingProcessingSheet() {
        processingSheet = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self else { return }
            self.appModel.dependencySetupIsForBurning = true
            self.appModel.showDependencySetup = true
        }
    }

    func restartInterruptedTask(for itemID: UUID? = nil) {
        guard let item = libraryItem(id: itemID ?? selectedItemID),
              processing(for: item.id)?.state == .interrupted else {
            return
        }
        appModel.restartInterruptedLibraryItem(item)
    }

    /// Versions put back into the queue from `jobs.json` at launch. A later bootstrap
    /// (after the library could not be opened) leaves them running too.
    private var resumedVersionIDs: Set<UUID> = []
    private var lastRunJobsHandled = false
    /// Items whose retry is being put into the queue, so a second click adds nothing.
    private var startingPartialRetries: Set<UUID> = []

    /// Tasks a force quit, a crash or a power loss stopped carry on (see
    /// `PipelineRunner.resume(record:writerLock:)`). Handled once per launch, before
    /// anything may overwrite the records; recording starts right after. While the library
    /// cannot be opened the records stay as they are and the next bootstrap tries again.
    private func resumeLastRunJobs() async -> Set<UUID> {
        guard !lastRunJobsHandled else { return resumedVersionIDs }
        let store = store
        let outcome = await LastRunJobs.resume(
            jobStore: jobStore,
            loadLibrary: { try await store.load() },
            runner: appModel.queue.runner
        )
        switch outcome {
        case .resumed(let versionIDs):
            lastRunJobsHandled = true
            resumedVersionIDs = versionIDs
        case .ownedByAnotherCopy:
            lastRunJobsHandled = true
        case .libraryUnavailable:
            break
        }
        return resumedVersionIDs
    }

    private func bootstrap() async {
        do {
            var interruptionError: Error?
            let resumed = await resumeLastRunJobs()
            do {
                _ = try await store.markActiveItemsInterrupted(excludingVersionIDs: resumed)
            } catch {
                interruptionError = error
            }
            // Only a failed read means the library cannot be opened.
            try await reloadLibrary()
            if !lastRunJobsHandled {
                // The library opened only now: the records are handled (and recording
                // starts) from what it says now.
                _ = await resumeLastRunJobs()
            }
            accessProblem = nil
            unsavedItemIDs = []
            // Downloads that were only shown from memory are not saved yet.
            queueSynchronizationGate.invalidateAfterFailure()
            restoreDamagedFileNotice()
            restoreExplicitSelectionIfAvailable()
            await discoverRecoveryIfNeeded()
            if let interruptionError {
                libraryOperationFailed(interruptionError)
            }
        } catch {
            if accessProblem != nil {
                // Another try that failed needs an answer of its own.
                showToast(CoreL10n.t(L.Library.cannotOpen), style: .warning)
            }
            accessProblem = Self.accessProblem(for: error)
        }
        bootstrapFinished = true
        isLoaded = true
        receiveQueue(appModel.queue.items)
        runPendingLibraryCommand()
        refreshFolderWatch()
        checkForDeletedFiles(afterNanoseconds: 0)
    }

    /// Reads the library again after it could not be opened.
    func retryOpeningLibrary() {
        guard accessProblem != nil else { return }
        Task { [weak self] in
            await self?.bootstrap()
        }
    }

    var updater: UpdateService { appModel.updater }

    /// The same steps as Check for Updates in the app menu: with open tasks it
    /// shows the reason in Settings instead.
    func checkForUpdates() {
        guard !updater.blockInstallDueToOpenTasks(count: appModel.queue.openTaskCount) else {
            appModel.openSettings(paneID: SettingsPane.general.rawValue)
            return
        }
        updater.checkForUpdates()
    }

    func showLibraryFileInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([store.fileURL])
    }

    private static func accessProblem(for error: Error) -> AccessProblem {
        if case LibraryStoreError.unsupportedSchemaVersion = error { return .newerVersion }
        return .unreadable
    }

    func addStreamLinks(_ links: [String]) async throws {
        guard !links.isEmpty else { throw StreamShelf.Problem.invalid }
        let incoming = try links.map { link -> MoongateCore.LibraryItem in
            guard let safe = StreamLink.permanent(link), let source = LibrarySourceDescriptor(urlString: safe.absoluteString) else {
                throw StreamShelf.Problem.invalid
            }
            var item = MoongateCore.LibraryItem(title: StreamLink.title(safe), source: source)
            item.onlinePlayback = true
            return item
        }
        envelope = try await store.mutate { library in
            for entry in incoming where !library.items.contains(where: { $0.onlinePlayback == true && $0.source == entry.source }) {
                library.items.append(entry)
            }
        }
        sidebarDestination = .all
        searchText = ""
    }

    func reloadLibrary() async throws {
        envelope = try await store.load()
        await refreshLibraryNotices()
        refreshFolderWatch()
    }

    private func refreshLibraryNotices() async {
        unreadableItemCount = await store.unreadableItemCount
        if let url = await store.damagedFileURL, url != reportedDamagedFileURL {
            reportedDamagedFileURL = url
            damagedFileURL = url
            UserDefaults.standard.set(url.lastPathComponent, forKey: Self.damagedFileDefaultsKey)
        }
    }

    private func restoreDamagedFileNotice() {
        guard damagedFileURL == nil,
              let name = UserDefaults.standard.string(forKey: Self.damagedFileDefaultsKey) else { return }
        let url = store.fileURL.deletingLastPathComponent().appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            UserDefaults.standard.removeObject(forKey: Self.damagedFileDefaultsKey)
            return
        }
        damagedFileURL = url
    }

    func dismissDamagedFileNotice() {
        damagedFileURL = nil
        UserDefaults.standard.removeObject(forKey: Self.damagedFileDefaultsKey)
    }

    func libraryOperationFailed(_ error: Error) {
        if case LibraryStoreError.unsupportedSchemaVersion = error {
            accessProblem = .newerVersion
        }
        // Trying again cannot help while the library cannot be opened.
        showToast(CoreL10n.t(accessProblem == nil ? L.Library.updateFailed : L.Library.cannotOpen), style: .warning)
    }

    private func discoverRecoveryIfNeeded() async {
        guard !UserDefaults.standard.bool(forKey: Self.recoveryScanDefaultsKey) else { return }
        do {
            recoveryCandidates = try await videosMissingFromLibrary()
            showRecoverySheet = !recoveryCandidates.isEmpty
            if recoveryCandidates.isEmpty {
                UserDefaults.standard.set(true, forKey: Self.recoveryScanDefaultsKey)
            }
        } catch {
            // A read-only scan is helpful but must never prevent the app shell
            // from opening. Nobody asked for it and trying again would not help,
            // so it is only logged.
            DiagnosticLog.shared.error("recovery scan failed: \(error.localizedDescription)", category: "library")
        }
    }

    private func videosMissingFromLibrary() async throws -> [LibraryRecoveredCandidate] {
        // The default folder and, when another one is chosen that does not
        // overlap it, that one too. Files are compared by where they really
        // are, so a video already in the library is never offered again.
        let defaultFolder = ViewModel.appDownloadsDirectory
        var candidates: [LibraryRecoveredCandidate] = []
        for folder in DownloadsFolder.libraryFolders(current: appModel.downloadsDirectory, defaultURL: defaultFolder) {
            let rootPath = DownloadsFolder.storedPath(for: folder, defaultURL: defaultFolder)
            candidates += try await store.discoverLegacyDownloads(at: folder, rootPath: rootPath)
        }
        let known = try await store.knownArtifactLocations()
        return DownloadsFolder.videosMissingFromLibrary(candidates, knownLocations: known, defaultURL: defaultFolder)
    }

    // MARK: - File menu

    /// The File menu can ask before the library has been read, also by opening
    /// the main window first, or while a sheet is up. The request waits until
    /// the library is there and the sheet is gone.
    private func runPendingLibraryCommand() {
        guard isLoaded, let command = AppWorkspaceCommand.pendingLibraryCommand else { return }
        let showsItsSheet = Self.isSheetOpen(for: command, recovery: showRecoverySheet, backups: showBackupSheet)
        guard showsItsSheet || !isPresentingSheet else { return }
        AppWorkspaceCommand.pendingLibraryCommand = nil
        // Its sheet is already up; asking again must not reopen it later.
        guard !showsItsSheet else { return }
        switch command {
        case AppWorkspaceCommand.findVideosOnDiskRequested:
            findVideosOnDisk()
        case AppWorkspaceCommand.restoreFromBackupRequested:
            presentBackups()
        default:
            break
        }
    }

    nonisolated static func isSheetOpen(for command: Notification.Name, recovery: Bool, backups: Bool) -> Bool {
        switch command {
        case AppWorkspaceCommand.findVideosOnDiskRequested: return recovery
        case AppWorkspaceCommand.restoreFromBackupRequested: return backups
        default: return false
        }
    }

    private var isPresentingSheet: Bool {
        processingSheet != nil || showRecoverySheet || showBackupSheet
            || appModel.showDependencySetup || appModel.loginSite != nil
            || appModel.localRecognitionTaskSetupID != nil
            || MainWindowPresenter.shared.window?.attachedSheet != nil
    }

    func findVideosOnDisk() {
        guard libraryAcceptsChanges() else { return }
        if let reason = Self.findOnDiskBlocker(appModel.queue.items.map { ($0.stage, $0.isPaused) }) {
            showToast(reason, style: .warning)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let candidates = try await videosMissingFromLibrary()
                guard !candidates.isEmpty else {
                    showToast(CoreL10n.t(L.Library.findOnDiskNothingNew))
                    return
                }
                recoveryCandidates = candidates
                showRecoverySheet = true
            } catch {
                libraryOperationFailed(error)
            }
        }
    }

    /// An unfinished download has partial videos in the same folder. A paused
    /// one never finishes by itself, so waiting for it would not help.
    static func findOnDiskBlocker(_ tasks: [(stage: QueueManager.ItemStage, isPaused: Bool)]) -> String? {
        let writing = tasks.filter { writesFiles($0.stage) }
        guard !writing.isEmpty else { return nil }
        let allPaused = writing.allSatisfy { $0.isPaused && $0.stage != .cancelling }
        return CoreL10n.t(allPaused ? L.Library.findOnDiskPaused : L.Library.findOnDiskWait)
    }

    private static func writesFiles(_ stage: QueueManager.ItemStage) -> Bool {
        switch stage {
        case .downloading, .translating, .burning, .cancelling: return true
        case .queued, .done, .failed, .cancelled: return false
        }
    }

    func presentBackups() {
        guard libraryAcceptsChanges() else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                backups = try await store.backups()
                showBackupSheet = true
            } catch {
                showToast(CoreL10n.t(L.Library.backupFailed), style: .warning)
            }
        }
    }

    func restore(from backup: LibraryBackup) {
        showBackupSheet = false
        Task { [weak self] in
            guard let self else { return }
            do {
                let previousIDs = Set(envelope.items.map(\.id))
                let count = try await store.importBackup(at: backup.url)
                try await reloadLibrary()
                // A video that is back can be saved to again.
                let restored = envelope.items.filter { !previousIDs.contains($0.id) }
                resumeQueueUpdates(for: restored.map(\.id))
                showToast(
                    Self.restoreResult(restored: count, unreadable: backup.unreadableItemCount),
                    style: backup.unreadableItemCount > 0 ? .warning : .info
                )
            } catch {
                showToast(CoreL10n.t(L.Library.backupFailed), style: .warning)
            }
        }
    }

    static func restoreResult(restored: Int, unreadable: Int) -> String {
        switch (restored, unreadable) {
        case (0, 0): return CoreL10n.t(L.Library.backupNothingNew)
        case (0, _): return CoreL10n.t(L.Library.backupNothingNewUnreadable, unreadable)
        case (_, 0): return CoreL10n.t(L.Library.backupRestored, restored)
        default: return CoreL10n.t(L.Library.backupRestoredUnreadable, restored, unreadable)
        }
    }

    func libraryAcceptsChanges() -> Bool {
        guard accessProblem == nil else {
            showToast(CoreL10n.t(L.Library.cannotOpen), style: .warning)
            return false
        }
        return true
    }

    /// Saves one change to the library as it is stored now. Never write back a
    /// whole item from `envelope`: a task may have saved a newer one.
    private func saveEdit(_ edit: @escaping @Sendable (LibraryStore) async throws -> Void) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await edit(store)
                try await reloadLibrary()
            } catch {
                libraryOperationFailed(error)
            }
        }
    }

    func retrySubtitleSearch() {
        guard subtitleSearchStatus == .incomplete else { return }
        subtitleSearch.allowRetryForUnreadableFiles()
        subtitleSearchNeedsPreparation = true
        rebuildProjectionCache()
    }

    private func refreshSubtitleSearchStatus() {
        let status = subtitleSearch.status(for: searchText)
        if subtitleSearchStatus != status { subtitleSearchStatus = status }
    }

    private func rebuildProjectionCache() {
        rebuildArtifactRoots()
        durableMembershipSignatures = LibraryProjection.membershipSignatures(in: envelope)
        // Subtitles are read only once someone searches, and both reading and
        // matching run off the main thread; only one hit per item comes back.
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !isSearching {
            subtitleSearchNeedsPreparation = true
        } else if subtitleSearchNeedsPreparation {
            subtitleSearchNeedsPreparation = false
            let root = ViewModel.appDownloadsDirectory
            // The legacy transcript key tracks separate screen-text files;
            // search ignores those and fingerprints only subtitle candidates.
            subtitleSearch.prepare(envelope.items.compactMap {
                SubtitleSource(item: $0, root: root, modificationDate: { _ in nil })
            })
        }
        subtitleSearch.search(searchText)
        projectedItems = LibraryProjection.items(
            in: envelope,
            filter: sidebarDestination.libraryFilter,
            searchQuery: searchText,
            liveProcessing: liveProcessing,
            subtitleMatches: isSearching ? subtitleSearch.matches(for: searchText) : []
        )
        let currentHits = subtitleSearch.currentHits
        let visibleHits = Dictionary(uniqueKeysWithValues: projectedItems.compactMap { item in
            currentHits[item.id].map { (item.id, $0) }
        })
        if subtitleMatches != visibleHits { subtitleMatches = visibleHits }
        refreshSubtitleSearchStatus()
        sidebarCounts = LibraryProjection.sidebarCounts(
            in: envelope,
            liveProcessing: liveProcessing
        )
        projectedMembershipSignatures = LibraryProjection.membershipSignatures(
            in: envelope,
            liveProcessing: liveProcessing
        )
    }

    private func clearSelectionIfRemoved() {
        guard let selectedItemID,
              !envelope.items.contains(where: { $0.id == selectedItemID }) else {
            return
        }
        self.selectedItemID = nil
    }

    /// The workbench must not continue to show an item that the current list
    /// filter/search no longer contains. Clear it rather than auto-selecting a
    /// different row so the person's next action remains explicit.
    private func clearSelectionIfHiddenByProjection() {
        guard let selectedItemID,
              !projectedItems.contains(where: { $0.id == selectedItemID }) else {
            return
        }
        self.selectedItemID = nil
    }

    func libraryItem(id: UUID?) -> MoongateCore.LibraryItem? {
        guard let id else { return nil }
        return envelope.items.first { $0.id == id }
    }

    private func restoreExplicitSelectionIfAvailable() {
        guard !restoredExplicitSelection else { return }
        restoredExplicitSelection = true
        guard let rawID = UserDefaults.standard.string(forKey: Self.selectedItemDefaultsKey),
              let savedID = UUID(uuidString: rawID),
              envelope.items.contains(where: { $0.id == savedID }) else {
            return
        }
        selectedItemID = savedID
    }

    private func persistExplicitSelection() {
        if let selectedItemID {
            UserDefaults.standard.set(selectedItemID.uuidString, forKey: Self.selectedItemDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.selectedItemDefaultsKey)
        }
    }

    private static let recoveryScanDefaultsKey = "v0.9.libraryRecoveryScanV1"
    private static let damagedFileDefaultsKey = "v0.9.libraryDamagedFileNotice"
    private static let selectedItemDefaultsKey = "v0.9.libraryWorkspace.selectedItemID"

    private func receiveQueue(_ items: [QueueManager.QueueItem]) {
        let activeQueueIDs = Set(items.map(\.id))
        artifactSnapshotCache = artifactSnapshotCache.filter { activeQueueIDs.contains($0.key) }
        queueRootPaths = queueRootPaths.filter { activeQueueIDs.contains($0.key) }
        recordingRoots.keep(only: activeQueueIDs)
        let snapshots = items.map { QueueLibrarySnapshot($0, artifacts: artifactsForQueueItem($0)) }
            .map { snapshot in
                var snapshot = snapshot
                snapshot.rootPath = queueRootPaths[snapshot.queueID]
                return snapshot
            }
        // A completed v1 and an active v2 can coexist in QueueManager. Prefer
        // the active/newest snapshot without `Dictionary(uniqueKeys...)`, which
        // would otherwise trap on the intentional shared library item id.
        var latestProcessing: [UUID: ProcessingSummary] = [:]
        var latestDetails: [UUID: LiveQueueDetails] = [:]
        for (item, snapshot) in zip(items, snapshots) {
            let current = latestProcessing[snapshot.libraryItemID]
            if current == nil
                || !current!.state.isActive
                || snapshot.processing.state.isActive {
                latestProcessing[snapshot.libraryItemID] = snapshot.processing
                var details = LiveQueueDetails(snapshot)
                if details.isWaitingForStageSlot {
                    details.isWaitingForStageSlot = Self.toolbarStageSlotWait(
                        foregroundParked: true,
                        backgroundConversionIsWorking: appModel.queue.runner.independentPlaybackConversionIsWorking(for: item)
                    )
                }
                details.isWaitingForJoinedConversionSlot =
                    appModel.queue.runner.joinedPlaybackConversionIsWaitingForSlot(for: item)
                latestDetails[snapshot.libraryItemID] = details
            }
        }
        scheduleLiveOverlayRefresh(processing: latestProcessing, details: latestDetails)
        guard bootstrapFinished else { return }
        scheduleQueueSynchronization(snapshots)
    }

    /// The folder a task's files are recorded under: its version's folder
    /// when the library has it and the task writes inside it, else the default
    /// folder, the chosen one or another known one that holds the task's
    /// folder, else the task's own folder. A task therefore keeps its folder
    /// when the download folder changes while it runs or waits to resume.
    private func recordingRoot(for item: QueueManager.QueueItem) -> URL {
        let destination = item.request.destinationDirectory
        let existing = envelope.items.first { $0.id == item.libraryItemID }?
            .versions.first { $0.id == item.libraryVersionID }
        let existingRoot = existing?.root(default: ViewModel.appDownloadsDirectory)
        let chosen = appModel.downloadsDirectory
        let key = QueueRecordingRoots.Key(
            destination: destination.standardizedFileURL.path,
            versionRoot: existingRoot?.standardizedFileURL.path,
            chosenFolder: chosen.standardizedFileURL.path
        )
        return recordingRoots.root(for: item.id, key: key) {
            // These three depend only on the key, so their answer can be kept.
            var stable: [URL] = []
            if let existingRoot { stable.append(existingRoot) }
            stable.append(ViewModel.appDownloadsDirectory)
            stable.append(chosen)
            if let root = stable.first(where: { DownloadsFolder.isLocated(destination, inside: $0) }) {
                return (root, true)
            }
            // Another known folder, or the task's own: looked up again next time.
            let known = Set(artifactRootPaths.values).sorted().map { URL(fileURLWithPath: $0, isDirectory: true) }
            return (known.first { DownloadsFolder.isLocated(destination, inside: $0) } ?? destination, false)
        }
    }

    private func artifactsForQueueItem(_ item: QueueManager.QueueItem) -> [LibraryArtifact] {
        let root = recordingRoot(for: item)
        let rootPath = DownloadsFolder.storedPath(for: root, defaultURL: ViewModel.appDownloadsDirectory)
        queueRootPaths[item.id] = rootPath
        let fingerprint = QueueArtifactFingerprint(
            paths: item.resultFiles.map { $0.standardizedFileURL.path }.sorted(),
            subtitleMode: item.chineseMode,
            stage: item.stage
        )
        if let cached = artifactSnapshotCache[item.id], cached.fingerprint == fingerprint, cached.rootPath == rootPath {
            registerRoot(rootPath, for: cached.artifacts)
            return cached.artifacts
        }
        let recorded = QueueLibrarySnapshot.libraryArtifacts(from: item, root: root)
        registerRoot(rootPath, for: recorded)
        let artifacts = relinkedArtifacts.applied(
            to: recorded,
            versionID: item.libraryVersionID,
            isMissing: isFileMissing
        )
        artifactSnapshotCache[item.id] = CachedQueueArtifacts(
            fingerprint: fingerprint,
            artifacts: artifacts,
            rootPath: rootPath
        )
        registerRoot(rootPath, for: artifacts)
        return artifacts
    }

    /// Remembers which folder these queue files are in until the library has them.
    private func registerRoot(_ rootPath: String?, for artifacts: [LibraryArtifact]) {
        for artifact in artifacts {
            queueArtifactRootPaths[artifact.id] = rootPath
            if let rootPath { artifactRootPaths[artifact.id] = rootPath }
        }
    }

    /// Publishes the active overlay at most eight times per second. This keeps
    /// progress and ETA legible without asking SwiftUI to rebuild a thousand-row
    /// library on every subprocess update.
    private func scheduleLiveOverlayRefresh(
        processing: [UUID: ProcessingSummary],
        details: [UUID: LiveQueueDetails]
    ) {
        pendingLiveProcessing = processing
        pendingLiveQueueDetails = details
        guard liveOverlayRefreshTask == nil else { return }

        let elapsed = Date().timeIntervalSince(lastLiveOverlayRefresh)
        let wait = max(0, (1.0 / 8.0) - elapsed)
        liveOverlayRefreshTask = Task { [weak self] in
            if wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            let nextProcessing = self.pendingLiveProcessing
            let affectedItemIDs = Set(self.liveProcessing.keys).union(nextProcessing.keys)
            let requiresProjectionRefresh = affectedItemIDs.contains { itemID in
                guard let projectedMembership = self.projectedMembershipSignatures[itemID] else {
                    // A newly enqueued item becomes visible through the
                    // immediate durable sync; do not scan every saved record
                    // while that small write is in flight.
                    return false
                }
                let nextMembership = nextProcessing[itemID]
                    .map(LibraryProjectionMembership.init)
                    ?? self.durableMembershipSignatures[itemID]
                return nextMembership != projectedMembership
            }
            self.liveProcessing = nextProcessing
            self.liveQueueDetails = self.pendingLiveQueueDetails
            self.lastLiveOverlayRefresh = Date()
            self.liveOverlayRefreshTask = nil
            if requiresProjectionRefresh {
                self.rebuildProjectionCache()
                self.clearSelectionIfHiddenByProjection()
            }
        }
    }

    private func scheduleQueueSynchronization(_ snapshots: [QueueLibrarySnapshot]) {
        let signatures = Dictionary(uniqueKeysWithValues: snapshots.map {
            ($0.queueID, QueueDurableSignature(snapshot: $0))
        })
        guard queueSynchronizationGate.shouldSchedule(signatures) else { return }
        queueSyncTask?.cancel()
        queueSyncGeneration &+= 1
        let generation = queueSyncGeneration
        queueSyncTask = Task { [weak self, snapshots] in
            guard !Task.isCancelled, let self,
                  self.isCurrentQueueSync(generation) else {
                return
            }
            await self.synchronizeQueue(snapshots, generation: generation)
        }
    }

    private func isCurrentQueueSync(_ generation: Int) -> Bool {
        !Task.isCancelled && generation == queueSyncGeneration
    }

    private func synchronizeQueue(_ snapshots: [QueueLibrarySnapshot], generation: Int) async {
        guard isCurrentQueueSync(generation) else { return }
        let visibleSnapshots = snapshots.filter {
            !suppressedQueueLibraryItemIDs.contains($0.libraryItemID)
                && !suppressedQueueVersionIDs.contains($0.libraryVersionID)
        }
        guard !visibleSnapshots.isEmpty else { return }
        guard accessProblem == nil else {
            showWithoutSaving(visibleSnapshots)
            return
        }
        do {
            let stored = try await store.mutate { library in
                // A newer snapshot cancels this task; its state wins.
                guard !Task.isCancelled else { return }
                Self.apply(visibleSnapshots, to: &library)
            }
            guard isCurrentQueueSync(generation) else { return }
            if stored != envelope {
                envelope = stored
            }
            await refreshLibraryNotices()
        } catch {
            if isCurrentQueueSync(generation) {
                libraryOperationFailed(error)
                // A failed write must not make the same durable state look
                // settled. The next queue update may retry it safely.
                queueSynchronizationGate.invalidateAfterFailure()
                if accessProblem != nil {
                    showWithoutSaving(visibleSnapshots)
                }
            }
        }
    }

    /// The library file cannot be used, so a download is shown in the list for
    /// this session only. The window says that it is not being saved.
    private func showWithoutSaving(_ snapshots: [QueueLibrarySnapshot]) {
        var shown = envelope
        Self.apply(snapshots, to: &shown)
        unsavedItemIDs.formUnion(Set(shown.items.map(\.id)).subtracting(envelope.items.map(\.id)))
        if shown != envelope {
            envelope = shown
        }
    }

    /// The task's files plus the exports recorded under the version that
    /// the task's own file list cannot know about, and the files made
    /// afterwards: the subtitle document a correction created (M3c) and the
    /// on-screen text.
    nonisolated static func keepingExports(
        of version: LibraryVersion,
        in artifacts: [LibraryArtifact]
    ) -> [LibraryArtifact] {
        let paths = Set(artifacts.map(\.relativePath))
        let keptRoles: Set<LibraryArtifactRole> = [.export, .subtitleDocument, .screenText]
        return artifacts + version.artifacts.filter { keptRoles.contains($0.role) && !paths.contains($0.relativePath) }
    }

    nonisolated private static func apply(
        _ snapshots: [QueueLibrarySnapshot],
        to stored: inout LibraryEnvelope
    ) {
        for snapshot in snapshots {
            if let itemIndex = stored.items.firstIndex(where: { $0.id == snapshot.libraryItemID }) {
                var item = stored.items[itemIndex]
                item.title = snapshot.title
                item.source = item.source ?? snapshot.source
                item.thumbnail = snapshot.thumbnail ?? item.thumbnail

                if let versionIndex = item.versions.firstIndex(where: { $0.id == snapshot.libraryVersionID }) {
                    let previous = item.versions[versionIndex]
                    let stateChanged = previous.processing.state != snapshot.processing.state
                        || previous.processing.stage != snapshot.processing.stage
                    let attentionChanged = previous.processing.attention?.kind != snapshot.processing.attention?.kind
                        || previous.processing.attention?.title != snapshot.processing.attention?.title
                        || previous.processing.attention?.summary != snapshot.processing.attention?.summary
                        || previous.processing.attention?.primaryAction != snapshot.processing.attention?.primaryAction
                        || previous.processing.attention?.stage != snapshot.processing.attention?.stage
                        || previous.processing.attention?.failure?.cause != snapshot.processing.attention?.failure?.cause
                    let configurationChanged = previous.processing.actualModels != snapshot.processing.actualModels
                        || previous.processing.configuration != snapshot.processing.configuration
                        || attentionChanged
                    // A burned video made afterwards is recorded under the
                    // version but never in its task's files: keep it.
                    let merged = Self.keepingExports(of: previous, in: snapshot.artifacts)
                    let artifactsChanged = !snapshot.artifacts.isEmpty && previous.artifacts != merged

                    // Queue progress is a high-frequency in-memory overlay.
                    // Persist only structural phase/config/artifact changes so
                    // four concurrent tasks do not rewrite library.json on
                    // every tick while their list rows stay live.
                    if stateChanged || configurationChanged || artifactsChanged {
                        item.versions[versionIndex].processing = snapshot.processing
                    }
                    if artifactsChanged {
                        item.versions[versionIndex].artifacts = merged
                        item.versions[versionIndex].rootPath = snapshot.rootPath
                    }
                    // Mirrors the task's note: set when its conversion kept the
                    // original, cleared when a retry or a later conversion resets it.
                    let keptOriginal: Bool? = snapshot.playbackConversionKeptOriginal ? true : nil
                    if previous.playbackConversionKeptOriginal != keptOriginal {
                        item.versions[versionIndex].playbackConversionKeptOriginal = keptOriginal
                    }
                    // Keep active rows stable while their progress ticks.
                    // Move a record only when it enters/leaves a terminal
                    // state, matching the product rule “no list jumping”.
                    if stateChanged, previous.processing.state.isActive != snapshot.processing.state.isActive {
                        item.updatedAt = snapshot.updatedAt
                    }
                } else {
                    let nextVersion = (item.versions.map(\.number).max() ?? 0) + 1
                    item.versions.append(
                        LibraryVersion(
                            id: snapshot.libraryVersionID,
                            number: nextVersion,
                            processing: snapshot.processing,
                            artifacts: snapshot.artifacts,
                            createdAt: snapshot.createdAt,
                            rootPath: snapshot.rootPath,
                            playbackConversionKeptOriginal: snapshot.playbackConversionKeptOriginal
                        )
                    )
                    item.updatedAt = snapshot.updatedAt
                }
                stored.items[itemIndex] = item
            } else {
                let version = LibraryVersion(
                    id: snapshot.libraryVersionID,
                    number: 1,
                    processing: snapshot.processing,
                    artifacts: snapshot.artifacts,
                    createdAt: snapshot.createdAt,
                    rootPath: snapshot.rootPath,
                    playbackConversionKeptOriginal: snapshot.playbackConversionKeptOriginal
                )
                stored.items.append(
                    MoongateCore.LibraryItem(
                        id: snapshot.libraryItemID,
                        title: snapshot.title,
                        source: snapshot.source,
                        thumbnail: snapshot.thumbnail,
                        versions: [version],
                        createdAt: snapshot.createdAt,
                        updatedAt: snapshot.updatedAt
                    )
                )
            }
        }
    }
}

private struct QueueLibrarySnapshot: Sendable {
    let queueID: UUID
    let libraryItemID: UUID
    let libraryVersionID: UUID
    let title: String
    let source: LibrarySourceDescriptor?
    let thumbnail: LibrarySourceDescriptor?
    let processing: ProcessingSummary
    let artifacts: [LibraryArtifact]
    /// The folder `artifacts` are relative to when it is not the default one.
    var rootPath: String?
    let speedText: String?
    let remainingSeconds: Double?
    let remainingIsApproximate: Bool
    let isEstimatingRemaining: Bool
    let isPaused: Bool
    let isWaitingForSlot: Bool
    let isWaitingForResumeSlot: Bool
    let isWaitingForStageSlot: Bool
    let failureReason: String?
    let failureKind: LinkFailureKind?
    let classifiedFailure: MoongateCore.Failure?
    let queuedReadiness: LibraryWorkspaceModel.QueuedReadinessRecovery?
    let componentActivity: ComponentService.Activity?
    let phaseStatus: String?
    let isProgressIndeterminate: Bool
    let screenTextNote: String?
    let platformSubtitleQuestion: String?
    let backgroundConversionFraction: Double?
    let awaitingPaidConfirmation: JobRecord.PaidStage?
    /// The task's 2K/4K playback conversion failed and the original was kept.
    /// Saved on the version, so the library still says so after a restart.
    let playbackConversionKeptOriginal: Bool
    let createdAt: Date
    let updatedAt: Date

    @MainActor
    init(_ item: QueueManager.QueueItem, artifacts: [LibraryArtifact]? = nil) {
        let now = Date()
        queueID = item.id
        libraryItemID = item.libraryItemID
        libraryVersionID = item.libraryVersionID
        title = item.title
        source = LibrarySourceDescriptor(urlString: item.request.url)
        thumbnail = item.thumbnailURL.flatMap { LibrarySourceDescriptor(urlString: $0.absoluteString) }
        processing = Self.processingSummary(for: item, updatedAt: now)
        self.artifacts = artifacts ?? Self.libraryArtifacts(from: item, root: ViewModel.appDownloadsDirectory)
        speedText = item.speedText
        remainingSeconds = item.remainingSeconds
        remainingIsApproximate = item.remainingIsApproximate
        isEstimatingRemaining = item.isEstimatingRemaining
        isPaused = item.isPaused && item.stage != .cancelling
        isWaitingForSlot = item.stage == .queued && !item.isDeferredDraft && !item.isPaused
        isWaitingForResumeSlot = item.isWaitingForResumeSlot
        isWaitingForStageSlot = item.isWaitingForStageSlot
        let shownFailure = Self.failure(for: item)
        failureReason = shownFailure?.reason
        failureKind = shownFailure?.kind
        classifiedFailure = item.stage.isFailed ? item.failure : nil
        queuedReadiness = LibraryWorkspaceModel.queuedReadiness(for: item)
        componentActivity = item.componentActivity
        phaseStatus = Self.screenTextStatus(for: item)
        isProgressIndeterminate = LibraryWorkspaceModel.progressIsIndeterminate(
            stage: item.stage,
            phase: item.progressPhase,
            phaseProgress: item.progress,
            isPaused: item.isPaused
        )
        screenTextNote = Self.screenTextNote(for: item)
        platformSubtitleQuestion = Self.platformSubtitleQuestion(for: item)
        // A finished conversion waits for the task's next step to be taken; it is not
        // "converting" any more meanwhile.
        backgroundConversionFraction = item.progressPhase == .transcode
            ? nil
            : item.backgroundConversionProgress.flatMap { $0 < 1 ? $0 : nil }
        awaitingPaidConfirmation = item.stage.isFailed ? item.awaitingPaidConfirmation : nil
        playbackConversionKeptOriginal = item.playbackConversionNote != nil
        createdAt = now
        updatedAt = now
    }

    /// The on-screen text and term gloss steps' own status while they run. Every
    /// other phase is described by its stage label, speed and remaining time, as before.
    /// The lookup of a song's public lyrics says so too while LRCLIB is asked, a
    /// second or two before the translation takes its slot.
    @MainActor
    private static func screenTextStatus(for item: QueueManager.QueueItem) -> String? {
        if !item.isPaused, item.stage == .downloading || item.stage == .translating, let status = item.statusText,
           status == CoreL10n.t(L.Lyrics.searching) {
            return status
        }
        guard item.stage == .translating, item.progressPhase == .screenText || item.progressPhase == .glosses,
              !item.isPaused,
              let status = item.statusText else { return nil }
        let line = LinkFailureClassifier.sanitizedReason(status)
        return line.isEmpty ? nil : line
    }

    /// Asked from the moment the link is read until the task ends, while the person has
    /// not chosen. A task that ended otherwise (failed, cancelled) asks nothing.
    @MainActor
    private static func platformSubtitleQuestion(for item: QueueManager.QueueItem) -> String? {
        guard item.request.platformTargetUse == .ask, item.chineseMode.requiresTranslation else { return nil }
        switch item.stage {
        case .queued, .downloading, .translating:
            return item.settings.translationTargetLanguage
        case .failed:
            return item.awaitingSubtitleSourceChoice ? item.settings.translationTargetLanguage : nil
        case .burning, .done, .cancelling, .cancelled:
            return nil
        }
    }

    /// The note the on-screen text step left on a task that otherwise finished fine,
    /// after the one a failed 2K/4K playback conversion left (the original was kept).
    /// A partly finished task already carries them in its failure reason.
    /// Last, that the translation was checked against a song's public lyrics, only when
    /// it really was (a lookup that found nothing says nothing).
    @MainActor
    private static func screenTextNote(for item: QueueManager.QueueItem) -> String? {
        let lyricsNote = item.lyricsReferenceSource == nil
            ? nil
            : CoreL10n.t(L.Lyrics.inspectorChanged, item.lyricsChangedCueCount ?? 0)
        guard item.stage == .done, !item.partialFailure,
              let note = PipelineRunner.statusText(
                  PipelineRunner.statusText(item.playbackConversionNote, withNote: item.screenTextNote),
                  withNote: lyricsNote
              )
        else { return nil }
        let line = LinkFailureClassifier.sanitizedReason(note)
        return line.isEmpty ? nil : line
    }

    /// The reason a task stopped, reduced to one line that is safe to show:
    /// no query strings, credential-looking values or full local paths.
    @MainActor
    private static func failure(for item: QueueManager.QueueItem) -> (reason: String, kind: LinkFailureKind)? {
        let raw: String
        switch item.stage {
        case .failed(let reason):
            raw = reason
        case .done:
            guard item.partialFailure, let status = item.statusText else { return nil }
            raw = status
        case .queued, .cancelling, .downloading, .translating, .burning, .cancelled:
            return nil
        }
        let reason = LinkFailureClassifier.sanitizedReason(raw)
        guard !reason.isEmpty else { return nil }
        let kind = LibraryWorkspaceModel.liveFailureKind(
            needsLogin: item.needsLogin != nil,
            failure: item.stage.isFailed ? item.failure : nil
        )
        return (reason, kind)
    }

    @MainActor
    fileprivate static func processingSummary(for item: QueueManager.QueueItem, updatedAt: Date) -> ProcessingSummary {
        var state: LibraryItemState
        let stage: LibraryProcessingStage

        switch item.stage {
            case .queued:
                state = item.isDeferredDraft ? .queued : .downloading
                stage = .download
            case .cancelling:
                state = .cancelling
                stage = .recovery
            case .downloading:
                switch item.progressPhase {
                case .speechRecognition, .audioExtract, .subtitleSegment:
                    state = .transcribing
                    stage = .transcribe
                case .transcode:
                    state = .transcoding
                    stage = .transcode
                default:
                    state = .downloading
                    stage = .download
                }
            case .translating:
                state = .translating
                stage = .translate
            case .burning:
                state = .burning
                stage = .burning
            case .done:
                state = item.partialFailure ? .partialSuccess : .completed
                stage = .complete
            case .failed:
                // Waiting for the person to pick the subtitles is not a failure.
                state = item.needsLogin == nil && !item.awaitingSubtitleSourceChoice ? .failed : .needsAttention
                stage = .recovery
            case .cancelled:
                state = .cancelled
                stage = .complete
        }

        let actualSource = item.resolvedSubtitleSource?.selectedKind ?? item.request.primarySubtitleTrack?.sourceKind
        // The model that made this version's recognized subtitle: the one this task ran,
        // or, when it reused a recognized subtitle (a new style, a new translation), the
        // one that made that subtitle. Never the model the settings name now: a reprocess
        // that did not recognize again must not claim a model it never ran.
        let requestedTranscriptionModel: String?
        switch actualSource {
        case .localASR, .cloudASR:
            requestedTranscriptionModel = item.executedModels.transcription ?? item.inheritedTranscriptionModel
        default:
            requestedTranscriptionModel = nil
        }
        // The video's own subtitle was used: no translation service ran, so none is named.
        let requestedTranslationModel = item.chineseMode.requiresTranslation && !item.usedPlatformTranslation
            ? (item.settings.translationFollowsDefault ? item.settings.aiModel : item.settings.translationModel)
            : nil
        let safeTranslationModel = requestedTranslationModel?.isEmpty == true ? nil : requestedTranslationModel
        let configuration = LibraryProcessingConfiguration(
            outputFormat: item.request.outputFormat.rawValue,
            subtitleMode: item.chineseMode.rawValue,
            subtitleSource: actualSource?.rawValue,
            transcriptionModel: requestedTranscriptionModel,
            translationModel: safeTranslationModel,
            targetLanguage: item.chineseMode.requiresTranslation ? item.settings.translationTargetLanguage : nil,
            subtitleStyle: item.chineseMode == .off ? nil : item.settings.subtitleStyle.rawValue,
            quality: item.request.formatID,
            translationSource: item.usedPlatformTranslation ? PlatformTargetSubtitle.librarySourceValue : nil,
            // The lyrics this translation was checked against, or the person's "without lyrics".
            lyricsReference: item.lyricsReferenceSource
                ?? (item.declinesLyricsReference ? LibraryProcessingConfiguration.lyricsReferenceOff : nil)
        )
        let usesLocalRecognition = actualSource == .localASR || item.request.subtitleSourcePolicy == .forceLocalASR
        let usesCloudRecognition = actualSource == .cloudASR || item.request.subtitleSourcePolicy == .cloudASR
        let attention = ProcessingAttentionClassifier.classify(
            state: state,
            stage: stage,
            statusText: item.statusText,
            loginSite: item.needsLogin?.site,
            usesLocalRecognition: usesLocalRecognition,
            usesCloudRecognition: usesCloudRecognition,
            occurredAt: updatedAt,
            failure: item.stage.isFailed ? item.failure : nil,
            facts: state == .failed || state == .partialSuccess
                ? LibraryWorkspaceModel.stopFacts(
                    resultFiles: item.resultFiles,
                    usesLocalRecognition: usesLocalRecognition,
                    usesCloudRecognition: usesCloudRecognition,
                    fileExists: { FileManager.default.fileExists(atPath: $0.path) },
                    // The same readiness the runner asks for before it starts a task.
                    canRecognizeLocally: { LocalASRGeneratorFactory.make(settings: item.settings) != nil },
                    canRecognizeInCloud: {
                        CloudASRGeneratorFactory.make(
                            settings: item.settings,
                            localASRGenerator: LocalASRGeneratorFactory.make(settings: item.settings)
                        ) != nil
                    }
                )
                : nil
        )
        return ProcessingSummary(
            state: state,
            stage: stage,
            progress: item.overallProgress ?? item.progress ?? 0,
            actualModels: item.executedModels,
            configuration: configuration,
            attention: attention,
            updatedAt: updatedAt
        )
    }

    @MainActor
    static func libraryArtifacts(from item: QueueManager.QueueItem, root: URL) -> [LibraryArtifact] {
        let files = item.resultFiles
        let videoFiles = files.filter {
            QueueManager.videoExtensions.contains($0.pathExtension.lowercased())
        }
        // Burner inserts its new output before the still-clean input video.
        // Persist that distinction so a later vN reprocess can never burn
        // captions onto an already rendered result.
        let renderedVideo = item.chineseMode.requiresBurner && videoFiles.count > 1
            ? videoFiles.first?.standardizedFileURL
            : nil
        let root = root.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return files.compactMap { fileURL in
            let standardized = fileURL.standardizedFileURL
            guard standardized.path.hasPrefix(rootPrefix) else { return nil }
            let relativePath = String(standardized.path.dropFirst(rootPrefix.count))
            let role = LibraryArtifactRole.recorded(forFinishedFile: standardized, renderedVideo: renderedVideo)
            let values = try? standardized.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return try? LibraryArtifact(
                role: role,
                relativePath: relativePath,
                size: values?.fileSize.map(Int64.init),
                modifiedAt: values?.contentModificationDate
            )
        }
    }
}

/// Where each queue task's files are recorded, kept per queue id. The answer
/// is reused while the task's folder, its library version's folder and the
/// chosen downloads folder stay the same; one that came from the list of
/// other known folders is not kept, since that list grows as tasks finish.
struct QueueRecordingRoots {
    struct Key: Equatable {
        var destination: String
        var versionRoot: String?
        var chosenFolder: String
    }

    private var entries: [UUID: (key: Key, root: URL)] = [:]

    mutating func root(for queueID: UUID, key: Key, resolve: () -> (root: URL, cacheable: Bool)) -> URL {
        if let entry = entries[queueID], entry.key == key { return entry.root }
        let resolved = resolve()
        entries[queueID] = resolved.cacheable ? (key, resolved.root) : nil
        return resolved.root
    }

    mutating func keep(only queueIDs: Set<UUID>) {
        entries = entries.filter { queueIDs.contains($0.key) }
    }
}

private extension LibraryWorkspaceModel.LiveQueueDetails {
    init(_ snapshot: QueueLibrarySnapshot) {
        self.init(
            queueID: snapshot.queueID,
            speedText: snapshot.speedText,
            remainingSeconds: snapshot.remainingSeconds,
            remainingIsApproximate: snapshot.remainingIsApproximate,
            isEstimatingRemaining: snapshot.isEstimatingRemaining,
            isPaused: snapshot.isPaused,
            isWaitingForSlot: snapshot.isWaitingForSlot,
            isWaitingForResumeSlot: snapshot.isWaitingForResumeSlot,
            isWaitingForStageSlot: snapshot.isWaitingForStageSlot,
            failureReason: snapshot.failureReason,
            failureKind: snapshot.failureKind,
            classifiedFailure: snapshot.classifiedFailure,
            queuedReadiness: snapshot.queuedReadiness,
            componentActivity: snapshot.componentActivity,
            phaseStatus: snapshot.phaseStatus,
            isProgressIndeterminate: snapshot.isProgressIndeterminate,
            screenTextNote: snapshot.screenTextNote,
            platformSubtitleQuestion: snapshot.platformSubtitleQuestion,
            backgroundConversionFraction: snapshot.backgroundConversionFraction,
            awaitingPaidConfirmation: snapshot.awaitingPaidConfirmation
        )
    }
}
