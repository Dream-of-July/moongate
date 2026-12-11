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
        case .cancelling, .completed, .cancelled:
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

    static func percentText(_ processing: ProcessingSummary) -> String {
        "\(Int((processing.progress * 100).rounded()))%"
    }

    /// The single secondary line of a list row.
    static func rowSummary(
        item: MoongateCore.LibraryItem,
        processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?,
        localizer: Localizer
    ) -> String {
        let line = status(processing, details: details, localizer: localizer)
        guard let processing else { return line.text }
        if processing.state == .completed {
            return completedDetail(item, localizer: localizer)
        }
        guard showsProgress(processing), details?.isWaitingForSlot != true else {
            return line.text
        }
        var parts: [String] = [line.text, percentText(processing)]
        if details?.isPaused != true, let speed = details?.speedText, !speed.isEmpty {
            parts.append(speed)
        }
        return parts.joined(separator: " · ")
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
        switch attention.kind {
        case .loginRequired: return "person.crop.circle.badge.exclamationmark"
        case .fileMissing: return "questionmark.folder"
        case .capabilityUnavailable, .interrupted, .processingFailed, .needsReview:
            return "exclamationmark.triangle.fill"
        }
    }

    private static func attentionLabel(_ attention: ProcessingAttention, localizer: Localizer) -> String {
        switch attention.kind {
        case .loginRequired:
            return localizer.t(L.Library.loginRequiredGeneric)
        case .fileMissing:
            return localizer.t(L.Library.videoMoved)
        case .capabilityUnavailable:
            return attention.primaryAction == .configureCloudRecognition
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
        switch attention.kind {
        case .loginRequired:
            return localizer.t(L.Library.loginRequiredDetail)
        case .fileMissing:
            return localizer.t(L.Library.videoMovedDetail)
        case .capabilityUnavailable:
            return attention.primaryAction == .configureCloudRecognition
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
            switch attention.kind {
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
            return attentionDetail(attention, localizer: localizer)
        }
        return localizer.t(L.Library.processingFailedDetail)
    }

    // MARK: Progress

    static func liveDetail(_ details: LibraryWorkspaceModel.LiveQueueDetails?, localizer: Localizer) -> String {
        guard let details else { return localizer.t(L.Library.estimating) }
        var parts: [String] = []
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

    // MARK: Item facts

    static func completedDetail(_ item: MoongateCore.LibraryItem, localizer: Localizer) -> String {
        guard let format = videoFormat(item) else {
            return localizer.t(L.Library.saved)
        }
        return localizer.t(L.Library.savedWithFormat, format)
    }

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
        switch mode {
        case .off: return DownloadSubtitleOutcome.none.localizationKey
        case .burnOriginal: return DownloadSubtitleOutcome.original.localizationKey
        case .srtOnly: return DownloadSubtitleOutcome.translatedFile.localizationKey
        case .burnIn: return DownloadSubtitleOutcome.embeddedTranslation.localizationKey
        }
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
        case .thumbnail, .other: return localizer.t(L.Library.artifactOther)
        }
    }

    static func artifactSymbol(_ role: LibraryArtifactRole) -> String {
        switch role {
        case .video, .renderedVideo: return "film"
        case .sourceSubtitle, .translatedSubtitle: return "captions.bubble"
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

    static func actionTitle(_ action: LibraryWorkspaceModel.ItemAction, localizer: Localizer) -> String {
        switch action {
        case .start: return localizer.t(L.Library.start)
        case .fixRecognition(let recovery): return recovery.actionTitle
        case .pause: return localizer.t(L.Library.pause)
        case .resume: return localizer.t(L.Library.continueTask)
        case .login: return localizer.t(L.Download.actionLogin)
        case .updateComponents: return localizer.t(L.Download.actionCheckComponents)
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
        case .start, .resume, .play: return "play.fill"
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
        case .all: return localizer.t(L.Library.allVideos)
        case .active: return localizer.t(L.Library.active)
        case .needsAttention: return localizer.t(L.Library.needsAttention)
        case .completed: return localizer.t(L.Library.completed)
        case .pinned: return localizer.t(L.Library.pinned)
        case .tag(let tag): return tag
        }
    }
}

/// Symbol plus text for a status. The tone picks a style that stays legible
/// on a selected list row.
struct LibraryStatusLabel: View {
    let status: LibraryStatusLine
    var text: String?
    /// `.increased` on a selected (accent-highlighted) row, where a fixed
    /// orange would lose contrast.
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Label {
            Text(text ?? status.text)
                .lineLimit(1)
        } icon: {
            Image(systemName: status.symbol)
                .accessibilityHidden(true)
        }
        .foregroundStyle(usesWarningColor ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
    }

    private var usesWarningColor: Bool {
        status.tone == .warning && prominence != .increased
    }
}

/// The workspace's one transient message above the bottom edge. Plain
/// notices leave by themselves; a removal adds an Undo button that stays.
struct LibraryToastView: View {
    let toast: LibraryWorkspaceModel.Toast
    let performAction: (LibraryWorkspaceModel.Toast.Action) -> Void
    let dismiss: () -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(toast.style == .warning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            Text(toast.message)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if let action = toast.action {
                Button(actionTitle(action)) {
                    performAction(action)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help(localizer.t(L.Library.dismissNotice))
            .accessibilityLabel(localizer.t(L.Library.dismissNotice))
        }
        .font(.callout)
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
                .strokeBorder(.quaternary, lineWidth: Stroke.hairline)
        )
        .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        .frame(maxWidth: 480)
        .accessibilityElement(children: .contain)
    }

    private var symbol: String {
        switch toast.style {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle.fill"
        }
    }

    private func actionTitle(_ action: LibraryWorkspaceModel.Toast.Action) -> String {
        switch action {
        case .undoRemoval: return localizer.t(L.Library.undo)
        }
    }
}
