import Foundation
import MoongateCore

/// Settings persistence is deliberately scheduled behind an abstraction so UI typing can be
/// tested without waiting on wall-clock time.
@MainActor
protocol SettingsDraftScheduledWork: AnyObject {
    func cancel()
}

@MainActor
protocol SettingsDraftScheduling: AnyObject {
    @discardableResult
    func schedule(
        after delay: TimeInterval,
        operation: @escaping @MainActor () -> Void
    ) -> any SettingsDraftScheduledWork
}

@MainActor
final class MainQueueSettingsDraftScheduler: SettingsDraftScheduling {
    private final class Work: SettingsDraftScheduledWork {
        var task: Task<Void, Never>?

        func cancel() {
            task?.cancel()
            task = nil
        }
    }

    @discardableResult
    func schedule(
        after delay: TimeInterval,
        operation: @escaping @MainActor () -> Void
    ) -> any SettingsDraftScheduledWork {
        let work = Work()
        let nanoseconds = UInt64(max(delay, 0) * 1_000_000_000)
        work.task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            operation()
        }
        return work
    }
}

enum SettingsDraftChange {
    case ordinary
    case sensitive
}

/// Coordinates persistence for the settings editor.
///
/// Ordinary changes are coalesced behind a short debounce. Sensitive edits never flow through
/// that path: once one occurs, a caller must explicitly commit a current full draft successfully
/// before ordinary auto-persistence can resume.
@MainActor
final class SettingsDraftCoordinator {
    typealias Persistence = @MainActor () -> Bool

    private let scheduler: any SettingsDraftScheduling
    private let delay: TimeInterval
    private var scheduledWork: (any SettingsDraftScheduledWork)?
    private var generation: UInt64 = 0

    private(set) var requiresExplicitCommit = false

    init(
        scheduler: (any SettingsDraftScheduling)? = nil,
        delay: TimeInterval = 0.4
    ) {
        self.scheduler = scheduler ?? MainQueueSettingsDraftScheduler()
        self.delay = delay
    }

    func record(_ change: SettingsDraftChange, persist: @escaping Persistence) {
        switch change {
        case .ordinary:
            guard !requiresExplicitCommit else { return }
            scheduleOrdinaryPersistence(persist)
        case .sensitive:
            requiresExplicitCommit = true
            cancelPendingPersistence()
        }
    }

    @discardableResult
    func commitImmediately(_ persist: Persistence) -> Bool {
        cancelPendingPersistence()
        let didPersist = persist()
        if didPersist {
            requiresExplicitCommit = false
        }
        return didPersist
    }

    /// Tab changes and focus loss can submit a first edit, but a recovery
    /// write needs a deliberate action once the editor is offering Retry.
    @discardableResult
    func commitOnNavigation(hasFailedDraft: Bool, _ persist: Persistence) -> Bool {
        guard !hasFailedDraft else { return false }
        return commitImmediately(persist)
    }

    func discardPendingEdits() {
        cancelPendingPersistence()
        requiresExplicitCommit = false
    }

    func cancelPendingPersistence() {
        generation &+= 1
        scheduledWork?.cancel()
        scheduledWork = nil
    }

    private func scheduleOrdinaryPersistence(_ persist: @escaping Persistence) {
        cancelPendingPersistence()
        let scheduledGeneration = generation
        scheduledWork = scheduler.schedule(after: delay) { [weak self] in
            guard let self,
                  self.generation == scheduledGeneration,
                  !self.requiresExplicitCommit else { return }
            self.scheduledWork = nil
            _ = persist()
        }
    }
}


/// Three-way rebase, entirely in memory. An editor field wins only if the
/// person changed it; all other fields keep the newest application value.
struct SettingsDraftSnapshot: Equatable {
    let baseline: AppSettings
    let edited: AppSettings

    func rebased(onto current: AppSettings) -> AppSettings {
        guard current != baseline else { return edited }
        guard edited != baseline else { return current }
        var result = current
        func retainDraftEdit<Value: Equatable>(_ key: WritableKeyPath<AppSettings, Value>) {
            if edited[keyPath: key] != baseline[keyPath: key] {
                result[keyPath: key] = edited[keyPath: key]
            }
        }
        retainDraftEdit(\.translationProvider)
        retainDraftEdit(\.translationEngine)
        retainDraftEdit(\.localSubtitleSelection)
        retainDraftEdit(\.translationBaseURL)
        retainDraftEdit(\.translationModel)
        retainDraftEdit(\.translationAuthToken)
        retainDraftEdit(\.aiEngine)
        retainDraftEdit(\.aiBaseURL)
        retainDraftEdit(\.aiModel)
        retainDraftEdit(\.aiAuthToken)
        retainDraftEdit(\.translationFollowsDefault)
        retainDraftEdit(\.summaryFollowsDefault)
        retainDraftEdit(\.summaryEngine)
        retainDraftEdit(\.summaryBaseURL)
        retainDraftEdit(\.summaryModel)
        retainDraftEdit(\.summaryAuthToken)
        retainDraftEdit(\.subtitleStyle)
        retainDraftEdit(\.subtitleFontScale)
        retainDraftEdit(\.subtitlePosition)
        retainDraftEdit(\.subtitleColor)
        retainDraftEdit(\.maxBurnHeight)
        retainDraftEdit(\.maxConcurrentDownloads)
        retainDraftEdit(\.maxConcurrentBurns)
        retainDraftEdit(\.encodeBackend)
        retainDraftEdit(\.burnAlwaysH264)
        retainDraftEdit(\.lastSubtitleMode)
        retainDraftEdit(\.lastSubtitleLangs)
        retainDraftEdit(\.lastPrimarySubtitleTrackID)
        retainDraftEdit(\.lastOutputFormat)
        retainDraftEdit(\.lastPreferHDR)
        retainDraftEdit(\.defaultDownloadResolution)
        retainDraftEdit(\.downloadPrefersPlayableFormat)
        retainDraftEdit(\.appLanguage)
        retainDraftEdit(\.translationTargetLanguage)
        retainDraftEdit(\.preferredSourceLanguage)
        retainDraftEdit(\.subtitleRecognitionMode)
        retainDraftEdit(\.localRecognitionQuality)
        retainDraftEdit(\.onboardingCompleted)
        retainDraftEdit(\.smartTranslationPromptsEnabled)
        retainDraftEdit(\.localASREnabled)
        retainDraftEdit(\.localASRRuntimePath)
        retainDraftEdit(\.localASRModelPath)
        retainDraftEdit(\.distinguishVoices)
        retainDraftEdit(\.localASRModelID)
        retainDraftEdit(\.localASRPreciseModeEnabled)
        retainDraftEdit(\.localASRSidecarRuntimePath)
        retainDraftEdit(\.localASRSidecarModelPath)
        retainDraftEdit(\.localASRVADModelPath)
        retainDraftEdit(\.cloudASREnabled)
        retainDraftEdit(\.cloudASRConsentAccepted)
        retainDraftEdit(\.cloudASRBaseURL)
        retainDraftEdit(\.cloudASRModel)
        retainDraftEdit(\.cloudASRAuthToken)
        retainDraftEdit(\.completionNotificationsEnabled)
        retainDraftEdit(\.completionSoundEnabled)
        retainDraftEdit(\.downloadsFolderPath)
        retainDraftEdit(\.screenTextEnabled)
        retainDraftEdit(\.screenTextJudgement)
        retainDraftEdit(\.screenTextScreenshotConsentAccepted)
        retainDraftEdit(\.glossesEnabled)
        retainDraftEdit(\.lyricsReferenceEnabled)
        retainDraftEdit(\.platformTargetSubtitleChoice)
        return result
    }
}

/// Process-lifetime only. A closed editor can reopen its last failed draft,
/// but neither this snapshot nor its credentials are serialized by recovery.
struct SettingsDraftRecovery: Equatable {
    private(set) var failed: SettingsDraftSnapshot?
    var hasFailure: Bool { failed != nil }

    func editorValue(current: AppSettings) -> AppSettings {
        failed?.rebased(onto: current) ?? current
    }

    /// An unchanged healthy draft is a no-op. Once a write fails, the same
    /// candidate must actually write again even if live state now equals it.
    mutating func save(
        _ candidate: AppSettings, current: AppSettings, write: (AppSettings) throws -> Void
    ) -> Result<AppSettings?, Error> {
        guard hasFailure || candidate != current else { return .success(nil) }
        do {
            try write(candidate)
            failed = nil
            return .success(candidate)
        } catch {
            failed = SettingsDraftSnapshot(baseline: current, edited: candidate)
            return .failure(error)
        }
    }

    /// Discards only the in-memory editor draft. It does not undo any writes
    /// the existing credential store may have completed before reporting error.
    mutating func discard() { failed = nil }
}
