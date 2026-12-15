import AppKit
import MoongateCore
import SwiftUI

/// One line that says where an item stands: a symbol, a short text and a tone.
/// State is never carried by colour alone.
struct LibraryStatusLine: Equatable {
    enum Tone: Equatable {
        case normal
        case active
        case warning
    }

    let text: String
    let symbol: String
    let tone: Tone
    /// The task finished. Only then does a cover say where and when the video came
    /// from instead of a status word, and no symbol goes with it.
    var isComplete = false
}

/// Turns library and queue state into the words and symbols the workspace
/// shows. Raw queue diagnostics never pass through here unchanged: a failure
/// reason arrives already reduced to one sanitized line, and saved attention
/// records are rendered again from their type in the current language.
@MainActor
enum LibraryDisplay {
    // MARK: Status

    static func stageLabel(_ processing: ProcessingSummary?, localizer: Localizer) -> String {
        switch processing?.state {
        case .queued: return localizer.t(L.Library.queued)
        case .cancelling: return localizer.t(L.Library.cancelling)
        case .downloading: return localizer.t(L.Library.downloading)
        case .transcribing: return localizer.t(L.Library.transcribing)
        case .translating: return localizer.t(L.Library.translating)
        case .transcoding: return localizer.t(L.Library.transcoding)
        case .burning: return localizer.t(L.Library.burning)
        case .completed: return localizer.t(L.Library.completed)
        case .partialSuccess: return localizer.t(L.Library.partialSuccess)
        case .needsAttention: return localizer.t(L.Library.needsAttention)
        case .interrupted: return localizer.t(L.Library.interrupted)
        case .failed: return localizer.t(L.Library.processingFailed)
        case .cancelled: return localizer.t(L.Library.cancelled)
        case .none: return localizer.t(L.Library.unprocessed)
        }
    }

    private static func stageSymbol(_ state: LibraryItemState) -> String {
        switch state {
        case .downloading: return "arrow.down.circle"
        case .transcribing: return "waveform"
        case .translating: return "character.bubble"
        case .transcoding: return "arrow.triangle.2.circlepath"
        case .burning: return "captions.bubble"
        case .queued: return "clock"
        case .cancelling, .cancelled: return "xmark.circle"
        case .completed: return "checkmark.circle"
        case .partialSuccess, .needsAttention, .interrupted, .failed: return "exclamationmark.triangle.fill"
        }
    }

    static func status(
        _ processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?,
        localizer: Localizer
    ) -> LibraryStatusLine {
        guard let processing else {
            return LibraryStatusLine(
                text: localizer.t(L.Library.unprocessed),
                symbol: "circle.dashed",
                tone: .normal
            )
        }
        if processing.state == .partialSuccess {
            return LibraryStatusLine(
                text: localizer.t(L.Library.partialSuccess),
                symbol: "exclamationmark.triangle.fill",
                tone: .warning
            )
        }
        // Stopped before translating until the person picks the subtitles. Nothing
        // is wrong, so not in the warning colour.
        if processing.state == .needsAttention, details?.platformSubtitleQuestion != nil {
            return LibraryStatusLine(
                text: localizer.t(L.PlatformSubtitles.waitingForChoice),
                symbol: "captions.bubble",
                tone: .normal
            )
        }
        // Resumed after a force quit and stopped before a step that may cost money.
        // Nothing failed: it waits for a yes.
        if processing.state == .failed, details?.awaitingPaidConfirmation != nil {
            return LibraryStatusLine(
                text: localizer.t(L.Library.awaitingConfirmation),
                symbol: "pause.circle",
                tone: .normal
            )
        }
        if let attention = processing.attention {
            return LibraryStatusLine(
                text: attentionLabel(attention, localizer: localizer),
                symbol: attentionSymbol(attention),
                tone: .warning
            )
        }
        switch processing.state {
        case .queued:
            if let readiness = queuedReadinessDetail(details, localizer: localizer) {
                return LibraryStatusLine(text: readiness, symbol: "exclamationmark.triangle.fill", tone: .warning)
            }
            return LibraryStatusLine(text: localizer.t(L.Library.queued), symbol: "clock", tone: .normal)
        case .downloading, .transcribing, .translating, .transcoding, .burning:
            if details?.isPaused == true {
                return LibraryStatusLine(text: localizer.t(L.Library.paused), symbol: "pause.circle.fill", tone: .normal)
            }
            if details?.isWaitingForSlot == true {
                return LibraryStatusLine(text: localizer.t(L.Library.waitingForSlot), symbol: "clock", tone: .normal)
            }
            return LibraryStatusLine(
                text: stageLabel(processing, localizer: localizer),
                symbol: stageSymbol(processing.state),
                tone: .active
            )
        case .completed:
            return LibraryStatusLine(
                text: stageLabel(processing, localizer: localizer),
                symbol: stageSymbol(processing.state),
                tone: .normal,
                isComplete: true
            )
        case .cancelling, .cancelled:
            return LibraryStatusLine(
                text: stageLabel(processing, localizer: localizer),
                symbol: stageSymbol(processing.state),
                tone: .normal
            )
        case .partialSuccess, .needsAttention, .interrupted, .failed:
            return LibraryStatusLine(
                text: stageLabel(processing, localizer: localizer),
                symbol: stageSymbol(processing.state),
                tone: .warning
            )
        }
    }

    /// True while a progress value is worth drawing: the task has started and
    /// is not on its way out.
    static func showsProgress(_ processing: ProcessingSummary?) -> Bool {
        guard let state = processing?.state else { return false }
        return state.isRunning && state != .cancelling
    }

    static func queuedReadinessDetail(
        _ details: LibraryWorkspaceModel.LiveQueueDetails?,
        localizer: Localizer
    ) -> String? {
        switch details?.queuedReadiness {
        case .localSpeech:
            return localizer.t(L.Library.localRecognitionUnavailable)
        case .cloudASR:
            return localizer.t(L.Library.cloudRecognitionUnavailable)
        case .none:
            return nil
        }
    }

    // MARK: Attention

    private static func attentionSymbol(_ attention: ProcessingAttention) -> String {
        switch attention.resolvedKind {
        case .loginRequired: return "person.crop.circle.badge.exclamationmark"
        case .fileMissing: return "questionmark.folder"
        case .capabilityUnavailable, .interrupted, .processingFailed, .needsReview:
            return "exclamationmark.triangle.fill"
        }
    }

    private static func attentionLabel(_ attention: ProcessingAttention, localizer: Localizer) -> String {
        switch attention.resolvedKind {
        case .loginRequired:
            return localizer.t(L.Library.loginRequiredGeneric)
        case .fileMissing:
            return localizer.t(L.Library.videoMoved)
        case .capabilityUnavailable:
            return attention.resolvedPrimaryAction == .configureCloudRecognition
                ? localizer.t(L.Library.cloudRecognitionUnavailable)
                : localizer.t(L.Library.localRecognitionUnavailable)
        case .interrupted:
            return localizer.t(L.Library.interrupted)
        case .processingFailed:
            return localizer.t(L.Library.processingFailed)
        case .needsReview:
            return localizer.t(L.Library.needsAttention)
        }
    }

    private static func attentionDetail(_ attention: ProcessingAttention, localizer: Localizer) -> String {
        switch attention.resolvedKind {
        case .loginRequired:
            return localizer.t(L.Library.loginRequiredDetail)
        case .fileMissing:
            return localizer.t(L.Library.videoMovedDetail)
        case .capabilityUnavailable:
            return attention.resolvedPrimaryAction == .configureCloudRecognition
                ? localizer.t(L.Library.cloudRecognitionUnavailableDetail)
                : localizer.t(L.Library.localRecognitionUnavailableDetail)
        case .interrupted:
            return localizer.t(L.Library.interruptedDetail)
        case .processingFailed:
            return localizer.t(L.Library.processingFailedDetail)
        case .needsReview:
            return localizer.t(L.Library.needsReviewDetail)
        }
    }

    /// Why an item needs attention and what helps. A task that is still in
    /// memory contributes its own sanitized reason; a saved record explains
    /// itself from its type.
    static func problemDetail(
        _ processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?,
        localizer: Localizer
    ) -> String? {
        if processing?.state == .queued,
           let readiness = details?.queuedReadiness {
            switch readiness {
            case .localSpeech: return localizer.t(L.Library.localRecognitionUnavailableDetail)
            case .cloudASR: return localizer.t(L.Library.cloudRecognitionUnavailableDetail)
            }
        }
        guard let processing, processing.state.needsAttention else { return nil }
        if let attention = processing.attention {
            switch attention.resolvedKind {
            case .processingFailed, .needsReview:
                break
            case .loginRequired, .fileMissing, .capabilityUnavailable, .interrupted:
                return attentionDetail(attention, localizer: localizer)
            }
        }
        if let reason = details?.failureReason, !reason.isEmpty {
            return reason
        }
        if let attention = processing.attention {
            return savedFailureDetail(attention, localizer: localizer)
                ?? attentionDetail(attention, localizer: localizer)
        }
        return localizer.t(L.Library.processingFailedDetail)
    }

    /// A saved record keeps the classified cause, never the tool's sentence. These causes
    /// still say what helps after a restart; any other one reads as a plain failure.
    static func savedFailureDetail(_ attention: ProcessingAttention, localizer: Localizer) -> String? {
        switch attention.currentFailure?.kind {
        case .network?: return localizer.t(L.Download.failureNetwork)
        case .componentOutdated?: return localizer.t(L.Download.failureComponentOutdated)
        case .diskFull?: return localizer.t(L.Library.diskFullDetail)
        default: return nil
        }
    }

    // MARK: Progress

    static func liveDetail(_ details: LibraryWorkspaceModel.LiveQueueDetails?, localizer: Localizer) -> String {
        guard let details else { return localizer.t(L.Library.estimating) }
        if let activity = details.componentActivity { return activity.line(localizer) }
        var parts: [String] = []
        // The person has not said yet which subtitle to use; the task runs on meanwhile.
        if details.platformSubtitleQuestion != nil { parts.append(localizer.t(L.PlatformSubtitles.choicePending)) }
        // The on-screen text step says what it is doing (its first run prepares the
        // recogniser for a minute or more, with nothing else to show).
        if let status = details.phaseStatus, !status.isEmpty { parts.append(status) }
        // The playback conversion runs behind this step (the stage says the step in front).
        if let fraction = details.backgroundConversionFraction {
            parts.append(localizer.t(L.Library.backgroundConversion, Int((fraction * 100).rounded(.down))))
        }
        if let speed = details.speedText, !speed.isEmpty { parts.append(speed) }
        if let seconds = details.remainingSeconds {
            let minutes = max(1, Int((seconds / 60).rounded(.up)))
            parts.append(details.remainingIsApproximate
                ? localizer.t(L.Library.approximateMinutes, minutes)
                : localizer.t(L.Library.remainingMinutes, minutes))
        } else if details.isEstimatingRemaining {
            parts.append(localizer.t(L.Library.estimating))
        }
        return parts.isEmpty ? localizer.t(L.Library.processing) : parts.joined(separator: " · ")
    }

    /// The short line a cover and a list row show while a task runs: what it is doing
    /// and, once known, how long is left. Speed, conversion percentages and the other
    /// steps' notes stay in the task popover (`liveDetail`).
    static func compactDetail(
        _ status: LibraryStatusLine,
        details: LibraryWorkspaceModel.LiveQueueDetails?,
        localizer: Localizer
    ) -> String {
        // Preparing or updating the download components comes before the stage itself.
        let lead = details?.componentActivity?.line(localizer) ?? status.text
        guard let remaining = remainingTime(details, localizer: localizer) else { return lead }
        return "\(lead) · \(remaining)"
    }

    /// "剩余 3 分钟" or "约 3 分钟" once the task knows; nil while it is paused,
    /// waits for a slot or has no estimate yet.
    static func remainingTime(_ details: LibraryWorkspaceModel.LiveQueueDetails?, localizer: Localizer) -> String? {
        guard let details, !details.isPaused, !details.isWaitingForSlot,
              let seconds = details.remainingSeconds else { return nil }
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        return details.remainingIsApproximate
            ? localizer.t(L.Library.approximateMinutes, minutes)
            : localizer.t(L.Library.remainingMinutes, minutes)
    }

    /// What a finished video still has to say: the on-screen text step did not
    /// complete, or sent text only, or the 2K/4K playback conversion kept the
    /// original. nil while it runs or when it needs attention, where the status
    /// and the failure already speak. A task not started yet that will ask which
    /// subtitle to use says that instead.
    ///
    /// The live task, when there is one, says it all. Without one (after a
    /// restart, or once the queue forgot the task) only what the version saved
    /// is left: that the playback conversion kept the original.
    static func finishedNote(
        _ processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?,
        version: MoongateCore.LibraryVersion?,
        localizer: Localizer
    ) -> String? {
        // A task not started yet that will ask which subtitle to use says so quietly.
        if processing?.state == .queued, details?.platformSubtitleQuestion != nil,
           queuedReadinessDetail(details, localizer: localizer) == nil {
            return localizer.t(L.PlatformSubtitles.choicePending)
        }
        guard processing?.state == .completed else { return nil }
        if let details {
            guard let note = details.screenTextNote, !note.isEmpty else { return nil }
            return note
        }
        guard version?.playbackConversionKeptOriginal == true else { return nil }
        return localizer.t(L.Queue.playbackConversionKeptOriginal)
    }

    // MARK: Item facts

    static func videoFormat(_ item: MoongateCore.LibraryItem) -> String? {
        guard let artifact = item.latestVersion?.artifacts.first(where: {
            $0.role == .renderedVideo || $0.role == .video
        }) else {
            return nil
        }
        let format = URL(fileURLWithPath: artifact.relativePath).pathExtension.uppercased()
        return format.isEmpty ? nil : format
    }

    /// The site a video came from, the way people say it: `youtube.com`.
    static func sourceSite(_ item: MoongateCore.LibraryItem) -> String? {
        guard let source = item.source?.urlString else { return nil }
        let host = LinkFailureClassifier.displayHost(for: source)
        return host.isEmpty ? nil : host
    }

    static func subtitleOutcome(_ configuration: LibraryProcessingConfiguration?, localizer: Localizer) -> String? {
        guard let raw = configuration?.subtitleMode,
              let mode = ChineseSubtitleMode(rawValue: raw) else {
            return nil
        }
        return localizer.t(subtitleOutcomeKey(mode))
    }

    static func subtitleOutcomeKey(_ mode: ChineseSubtitleMode) -> String {
        BrowseWording.subtitleOutcomeKey(mode)
    }

    static func fileSize(_ bytes: Int64?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func artifactLabel(_ role: LibraryArtifactRole, localizer: Localizer) -> String {
        switch role {
        case .video: return localizer.t(L.Library.artifactVideo)
        case .sourceSubtitle: return localizer.t(L.Library.artifactSourceSubtitle)
        case .translatedSubtitle: return localizer.t(L.Library.artifactTranslatedSubtitle)
        case .renderedVideo: return localizer.t(L.Library.artifactRenderedVideo)
        case .subtitleDocument: return localizer.t(L.Subtitles.documentArtifact)
        case .screenText: return localizer.t(L.ScreenText.artifact)
        case .export: return localizer.t(L.Export.artifact)
        case .thumbnail, .other: return localizer.t(L.Library.artifactOther)
        }
    }

    /// The row title for a file: its kind, and the qualifier that tells it
    /// from another file of the same kind, if it has one.
    static func artifactLabel(_ file: LibraryFileList.File, localizer: Localizer) -> String {
        let words = [artifactLabel(file.role, localizer: localizer)]
            + file.qualifier.map { qualifierWord($0, localizer: localizer) }
        return words.joined(separator: " · ")
    }

    static func qualifierWord(_ part: LibraryFileList.QualifierPart, localizer: Localizer) -> String {
        switch part {
        case .platform: return localizer.t(L.Library.artifactFromPlatform)
        case .localRecognition: return localizer.t(L.Library.artifactFromLocalRecognition)
        case .cloudRecognition: return localizer.t(L.Library.artifactFromCloudRecognition)
        case .imported: return localizer.t(L.Library.artifactImported)
        case .fileType(let type): return type
        }
    }

    static func artifactSymbol(_ role: LibraryArtifactRole) -> String {
        switch role {
        case .video, .renderedVideo, .export: return "film"
        case .sourceSubtitle, .translatedSubtitle: return "captions.bubble"
        case .subtitleDocument: return "text.quote"
        case .screenText: return "text.viewfinder"
        case .thumbnail: return "photo"
        case .other: return "doc"
        }
    }

    static func reprocessStepLabel(_ step: ReprocessStep, localizer: Localizer) -> String {
        switch step {
        case .refreshVideo: return localizer.t(L.Library.reprocessRefreshVideo)
        case .transcribe: return localizer.t(L.Library.reprocessTranscribe)
        case .translate: return localizer.t(L.Library.reprocessTranslate)
        case .transcode: return localizer.t(L.Library.reprocessTranscode)
        case .burn: return localizer.t(L.Library.reprocessBurn)
        }
    }

    // MARK: Actions

    /// `componentsOutdated`: the task failed on an outdated download component, so the fix
    /// says it updates; a missing component keeps the wording that checks.
    static func actionTitle(
        _ action: LibraryWorkspaceModel.ItemAction, componentsOutdated: Bool = false, localizer: Localizer
    ) -> String {
        switch action {
        case .start: return localizer.t(L.Library.start)
        case .fixRecognition(let recovery): return recovery.actionTitle
        case .pause: return localizer.t(L.Library.pause)
        case .resume: return localizer.t(L.Library.continueTask)
        case .continuePaid(.translation): return localizer.t(L.Library.continueTranslation)
        case .continuePaid(.cloudRecognition): return localizer.t(L.Library.continueRecognition)
        case .login: return localizer.t(L.Download.actionLogin)
        case .updateComponents:
            return localizer.t(componentsOutdated ? L.Download.actionUpdateComponents : L.Download.actionCheckComponents)
        case .retry: return localizer.t(L.Common.retry)
        case .restart: return localizer.t(L.Library.restart)
        case .downloadAgain: return localizer.t(L.Library.retryDownload)
        case .locateFile: return localizer.t(L.Library.locateFileEllipsis)
        case .prepareLocalRecognition: return localizer.t(L.Library.enableLocalRecognition)
        case .configureCloudRecognition: return localizer.t(L.Library.configureCloudRecognition)
        case .play: return localizer.t(L.Library.play)
        case .revealInFinder: return localizer.t(L.Library.revealInFinder)
        }
    }

    static func actionSymbol(_ action: LibraryWorkspaceModel.ItemAction) -> String {
        switch action {
        case .start, .resume, .continuePaid, .play: return "play.fill"
        case .pause: return "pause.fill"
        case .login: return "person.crop.circle"
        case .updateComponents: return "shippingbox"
        case .retry, .restart, .downloadAgain: return "arrow.clockwise"
        case .locateFile: return "questionmark.folder"
        case .fixRecognition, .prepareLocalRecognition, .configureCloudRecognition: return "gearshape"
        case .revealInFinder: return "folder"
        }
    }

    static func filterTitle(
        _ destination: LibraryWorkspaceModel.SidebarDestination,
        localizer: Localizer
    ) -> String {
        switch destination {
        case .home: return localizer.t(L.Home.title)
        case .all: return localizer.t(L.Library.allVideos)
        case .active: return localizer.t(L.Library.active)
        case .needsAttention: return localizer.t(L.Library.needsAttention)
        case .completed: return localizer.t(L.Library.completed)
        case .pinned: return localizer.t(L.Library.pinned)
        case .tag(let tag): return tag
        }
    }
}

extension LibraryWorkspaceModel {
    /// The video's task failed because a download component is outdated, not missing. The
    /// same classified failure that makes `updateComponents` its action.
    func componentsAreOutdated(for itemID: UUID) -> Bool {
        Self.componentsAreOutdated(
            hasLiveTask: queueItem(for: itemID) != nil,
            liveFailureKind: liveQueueDetails[itemID]?.failureKind,
            saved: processing(for: itemID)
        )
    }

    /// A live task answers with its failure; after a restart the cause the saved record kept.
    static func componentsAreOutdated(
        hasLiveTask: Bool, liveFailureKind: LinkFailureKind?, saved: ProcessingSummary?
    ) -> Bool {
        if !hasLiveTask {
            return saved?.attention?.currentFailure?.kind == .componentOutdated
        }
        return liveFailureKind == .componentOutdated
    }
}

extension BrowseItemEntry {
    /// The entry's menu title. Only the card's own action depends on the video: updating
    /// components says so when they are outdated.
    @MainActor
    func title(localizer: Localizer, componentsOutdated: (UUID) -> Bool) -> String {
        if resumesPlayback { return localizer.t(L.Library.resumePlayback) }
        guard case .primary(let action) = command, let id = targets.first else {
            return command.title(localizer: localizer)
        }
        return LibraryDisplay.actionTitle(action, componentsOutdated: componentsOutdated(id), localizer: localizer)
    }
}

/// Symbol plus text for a status. Orange marks something to fix, on the symbol
/// only: orange text is too faint to read on a light background. The tone picks
/// a style that stays legible on a selected list row.
struct LibraryStatusLabel: View {
    let status: LibraryStatusLine
    var text: String?
    /// One line under a cover or in a list row; the task popover lets a failure's
    /// sentence wrap, so a warning such as "may cost money" is not cut off.
    var lineLimit = 1
    /// `.increased` on a selected (accent-highlighted) row, where a fixed
    /// orange would lose contrast.
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Label {
            Text(text ?? status.text)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: lineLimit > 1)
        } icon: {
            Image(systemName: status.symbol)
                .foregroundStyle(usesWarningColor ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
        }
        .foregroundStyle(.secondary)
    }

    private var usesWarningColor: Bool {
        status.tone == .warning && prominence != .increased
    }
}
