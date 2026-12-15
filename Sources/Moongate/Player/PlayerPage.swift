import AppKit
import MoongateCore
import SwiftUI

/// One video on the whole page, with soft subtitles over the clean picture
/// and its transcript in the inspector. What cannot play here shows its
/// cover, one sentence, and the button that helps.
struct PlayerPage<Info: View, ItemTools: ToolbarContent>: View {
    let itemID: UUID
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    let appearance: SubtitleOverlayAppearance
    /// The video's information, as the library's inspector shows it.
    @ViewBuilder let info: () -> Info
    /// Share, Export and the transcript's toggle, shared with the library page.
    @ToolbarContentBuilder let itemTools: () -> ItemTools
    @State private var session = PlaybackSession()
    @EnvironmentObject private var localizer: Localizer

    private var item: MoongateCore.LibraryItem? { workspace.item(for: itemID) }
    private var files: LibraryWorkspaceModel.FileStatus { workspace.fileStatus(for: itemID) }
    private var isPlayable: Bool { files.videoExists && files.embeddedPlayback == .supported && files.videoURL != nil }

    var body: some View {
        Group {
            if isPlayable, !session.failedToOpen, let player = session.player {
                NativeVideoPlayer(
                    session: session,
                    player: player,
                    appearance: appearance,
                    playbackRequestID: playbackRequestID,
                    playsFromBeginning: playbackRequest?.fromBeginning == true,
                    onPlaybackRequestHandled: { requestID in
                        DispatchQueue.main.async { workspace.consumePlaybackRequest(id: requestID) }
                    }
                )
                // Over the picture, not inside AVKit's overlay, so it can be
                // clicked; at the top, clear of the subtitles and the controls.
                .overlay(alignment: .topLeading) {
                    ResumeNoticeChip(session: session)
                        .padding(Spacing.xl)
                }
            } else if !session.failedToOpen, isPlayable || (files.videoExists && files.embeddedPlayback == .checking) {
                // Black first: most files open at once, and a spinner would only flash.
                DelayedProgressView(delay: DelayedProgressView.player)
            } else {
                unavailable
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Color.black.ignoresSafeArea() }
        .navigationTitle(item?.title ?? "")
        .navigationSubtitle(item.flatMap(LibraryDisplay.sourceSite) ?? "")
        .onExitCommand { browse.path = [] }
        // The whole toolbar in one place, so its order is the one written:
        // subtitles | share, export | transcript.
        .toolbar {
            subtitleTools
            ToolbarSpacer(.fixed)
            itemTools()
        }
        // The library's search filters the library; here the transcript has its own.
        .toolbar(removing: .search)
        .inspector(isPresented: $workspace.showInspector) {
            PlayerInspector(
                session: session, editing: transcriptEditing, screenTextEditing: screenTextEditing,
                subtitlesInProgress: subtitlesInProgress,
                request: workspace.inspectorRequest,
                consumeRequest: { [workspace] id in workspace.consumeInspectorRequest(id: id) },
                info: info
            )
                .inspectorColumnWidth(min: 260, ideal: 320, max: 420)
        }
        .focusedSceneValue(\.playbackSession, session)
        .onAppear(perform: syncSession)
        .onChange(of: files) { syncSession() }
        .onChange(of: subtitleKey) { syncSession() }
        .onChange(of: appearance) { session.setAppearance(appearance) }
        .onDisappear { session.close() }
    }

    // MARK: Session

    private var subtitleKey: String? { workspace.subtitleSource(for: itemID)?.key }

    private func syncSession() {
        session.setAppearance(appearance)
        session.trackPositions(of: itemID, in: browse.playbackPositions)
        session.setVideo(isPlayable ? files.videoURL : nil, hasBurnedSubtitles: files.videoHasBurnedSubtitles)
        // Old local subtitles on whisper's shortened VAD clock are repaired once, in the background.
        workspace.repairSubtitleClockIfNeeded(itemID: itemID)
        if let source = workspace.subtitleSource(for: itemID) {
            session.loadSubtitle(
                key: source.key, screenTextOrigin: ScreenTextOrigin(source), screenText: { source.loadScreenText() }
            ) { source.load() }
        } else {
            session.loadSubtitle(key: "") { nil }
        }
    }

    /// Corrections go through the library; the saved document is shown at
    /// once, on the picture and in the transcript.
    private var transcriptEditing: TranscriptEditing {
        let session = session
        return TranscriptEditing(canEdit: workspace.canEditSubtitles(itemID: itemID)) { [workspace, itemID] change in
            workspace.reviseSubtitles(change, itemID: itemID) { document in
                if let document { session.setDocument(document) }
            }
        }
    }

    /// Edits of the on-screen translations and the glosses show at once and
    /// are saved through the library in the background.
    private var screenTextEditing: ScreenTextEditing {
        let session = session
        return ScreenTextEditing(lock: workspace.screenTextEditLock(itemID: itemID)) { [workspace, itemID] edit in
            session.editScreenText(edit) { document in
                // Read as the save starts: the file this document came from.
                await workspace.saveScreenText(document, itemID: itemID, origin: session.screenTextOrigin)
            }
        }
    }

    /// The video's task is still making its subtitles: the transcript says which step
    /// it is on, not that there are none. nil when no task runs.
    private var subtitlesInProgress: TranscriptProgress? {
        let processing = workspace.processing(for: itemID)
        guard let state = processing?.state, state.isActive, state != .cancelling else { return nil }
        let details = workspace.queueDetails(for: itemID)
        let status = LibraryDisplay.status(processing, details: details, localizer: localizer)
        // Paused or waiting for a slot: the status says it all, and nothing turns.
        let isWorking = details?.isPaused != true && details?.isWaitingForSlot != true && state != .queued
        return TranscriptProgress(
            step: status.text,
            detail: isWorking ? LibraryDisplay.liveDetail(details, localizer: localizer) : "",
            isWorking: isWorking
        )
    }

    // MARK: Subtitle switch

    @ToolbarContentBuilder
    private var subtitleTools: some ToolbarContent {
        ToolbarItemGroup {
            SubtitleModePicker(session: session, inProgress: subtitlesInProgress?.step)
            SubtitleLayersMenu(session: session)
        }
    }

    private var playbackRequest: LibraryWorkspaceModel.PlaybackRequest? {
        guard let request = workspace.playbackRequest, request.itemID == itemID else { return nil }
        return request
    }

    private var playbackRequestID: UUID? { playbackRequest?.requestID }

    // MARK: Not playable here

    private var unavailable: some View {
        let processing = workspace.processing(for: itemID)
        let details = workspace.queueDetails(for: itemID)
        let reason = PlayerUnavailableReason.decide(
            files: files, processing: processing, details: details, failedToOpen: session.failedToOpen,
            conversionKeptOriginal: item?.latestVersion?.playbackConversionKeptOriginal == true
        )
        let status = LibraryDisplay.status(processing, details: details, localizer: localizer)
        let progress = shownProgress(reason, processing: processing, details: details)
        let description = secondLine(reason, progress: progress, processing: processing, details: details)
        return ContentUnavailableView {
            Label {
                Text(title(reason, status: status))
            } icon: {
                Image(systemName: symbol(reason, status: status))
            }
        } description: {
            VStack(spacing: Spacing.md) {
                if let progress {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                        .tint(details?.isPaused == true ? Color.secondary : Color.accentColor)
                        .frame(width: 280)
                }
                if let description {
                    Text(description)
                        .monospacedDigit()
                        .textSelection(.enabled)
                }
            }
        } actions: {
            actions(reason)
        }
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // The cover is a backdrop here, so it may run under the sidebar
            // and the toolbar.
            Color.clear
                .overlay {
                    VideoThumbnail(
                        url: item?.thumbnail.flatMap { URL(string: $0.urlString) },
                        cornerRadius: 0,
                        placeholderFont: .largeTitle
                    )
                    .blur(radius: 30)
                    .opacity(0.45)
                }
                .clipped()
                .ignoresSafeArea()
                .accessibilityHidden(true)
        }
        .environment(\.colorScheme, .dark)
    }

    private struct ShownProgress {
        /// nil animates the bar.
        let fraction: Double?
    }

    /// A bar while something runs: the conversion, or the task the video waits for.
    private func shownProgress(
        _ reason: PlayerUnavailableReason,
        processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?
    ) -> ShownProgress? {
        switch reason {
        case .converting:
            return ShownProgress(fraction: details?.backgroundConversionFraction ?? processing?.progress)
        case .processing:
            guard LibraryDisplay.showsProgress(processing), let processing else { return nil }
            return ShownProgress(fraction: details?.isProgressIndeterminate == true ? nil : processing.progress)
        case .undecodable, .unsupportedFormat, .cannotOpen, .fileMissing:
            return nil
        }
    }

    private func title(_ reason: PlayerUnavailableReason, status: LibraryStatusLine) -> String {
        switch reason {
        case .converting: return localizer.t(L.Library.playerConverting)
        // The codec's name means nothing here; the inspector keeps the format.
        case .undecodable: return localizer.t(L.Library.pictureUndecodable)
        case .unsupportedFormat: return localizer.t(L.Library.playerUnsupportedFormat)
        case .cannotOpen: return localizer.t(L.Library.playerCannotOpen)
        case .fileMissing: return localizer.t(L.Library.playerFileMissing)
        case .processing: return status.text
        }
    }

    private func symbol(_ reason: PlayerUnavailableReason, status: LibraryStatusLine) -> String {
        switch reason {
        case .converting: return "arrow.triangle.2.circlepath"
        case .undecodable, .unsupportedFormat, .cannotOpen: return "play.slash"
        case .fileMissing: return "questionmark.folder"
        case .processing: return status.symbol
        }
    }

    /// How far it is and how long is left, in the card's words; or what helps.
    private func secondLine(
        _ reason: PlayerUnavailableReason,
        progress: ShownProgress?,
        processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?
    ) -> String? {
        switch reason {
        case .converting, .processing:
            if reason == .processing,
               let problem = LibraryDisplay.problemDetail(processing, details: details, localizer: localizer) {
                return problem
            }
            var parts: [String] = []
            if let fraction = progress?.fraction, details?.isPaused != true {
                parts.append(BrowseAccessibility.percent(fraction))
            }
            // A conversion behind another step has no time of its own.
            if reason == .processing || details?.backgroundConversionFraction == nil,
               let remaining = LibraryDisplay.remainingTime(details, localizer: localizer) {
                parts.append(remaining)
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        case .undecodable(let conversionFailed):
            return conversionFailed ? localizer.t(L.Library.playerConversionFailed) : nil
        case .unsupportedFormat, .cannotOpen, .fileMissing:
            return nil
        }
    }

    @ViewBuilder
    private func actions(_ reason: PlayerUnavailableReason) -> some View {
        Group {
            switch reason {
            case .converting, .undecodable, .unsupportedFormat, .cannotOpen:
                if files.videoExists, !files.externalPlayers.isEmpty {
                    Menu(localizer.t(L.Library.openWithOtherApp)) {
                        ForEach(files.externalPlayers) { player in
                            Button(player.name) { workspace.openSelectedVideo(with: player) }
                        }
                    }
                    .menuStyle(.button)
                    .fixedSize()
                } else if reason == .unsupportedFormat || reason == .cannotOpen, files.videoExists,
                          let url = files.videoURL {
                    Button(localizer.t(L.Library.openInDefaultApp)) { NSWorkspace.shared.open(url) }
                } else if case .undecodable = reason, files.videoExists {
                    // Nothing installed here can show this picture.
                    Button(localizer.t(L.Library.revealInFinder)) { workspace.revealInFinder(itemID: itemID) }
                }
            case .fileMissing, .processing:
                if let action = workspace.primaryAction(for: itemID) {
                    Button(
                        LibraryDisplay.actionTitle(
                            action, componentsOutdated: workspace.componentsAreOutdated(for: itemID), localizer: localizer
                        ),
                        systemImage: LibraryDisplay.actionSymbol(action)
                    ) { browse.perform(action, on: itemID) }
                }
            }
        }
        .controlSize(.large)
    }
}

/// Why the picture is not on the player page, checked in this order: a conversion
/// that will make it playable, a picture this Mac cannot decode, a format the
/// built-in player does not open, a file that would not open after all, a file
/// that is gone, and last the task the video still waits for.
enum PlayerUnavailableReason: Equatable {
    case converting
    /// `conversionFailed`: the playback conversion was tried and kept the original.
    case undecodable(conversionFailed: Bool)
    case unsupportedFormat
    case cannotOpen
    case fileMissing
    case processing

    @MainActor
    static func decide(
        files: LibraryWorkspaceModel.FileStatus,
        processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?,
        failedToOpen: Bool,
        conversionKeptOriginal: Bool = false
    ) -> PlayerUnavailableReason {
        let converts = processing?.state == .transcoding || details?.backgroundConversionFraction != nil
        // A paused conversion still makes the video playable once it goes on: the task's
        // own line says it is paused, with Resume, rather than "this Mac cannot play it".
        if converts { return details?.isPaused == true ? .processing : .converting }
        if files.videoExists, case .undecodable = files.embeddedPlayback {
            return .undecodable(conversionFailed: conversionKeptOriginal)
        }
        if files.videoExists, files.embeddedPlayback == .unavailable { return .unsupportedFormat }
        if failedToOpen { return .cannotOpen }
        if files.videoURL != nil, !files.videoExists, processing?.state == .completed { return .fileMissing }
        return .processing
    }
}

/// "Resumed at 1:30" and Play from Beginning, briefly, after a video went
/// back to where it was left. It goes after a few seconds, or when the
/// person moves the time themselves.
struct ResumeNoticeChip: View {
    let session: PlaybackSession
    @EnvironmentObject private var localizer: Localizer

    static let visibleSeconds: Double = 6

    var body: some View {
        ZStack {
            if let notice = session.resumeNotice {
                GlassEffectContainer(spacing: Spacing.sm) {
                    HStack(spacing: Spacing.sm) {
                        Text(localizer.t(L.Library.resumedAt, Transcript.timeLabel(notice.seconds)))
                            .monospacedDigit()
                            .padding(.horizontal, Spacing.lg)
                            .padding(.vertical, Spacing.sm)
                            .glassEffect(.regular, in: .capsule)
                        // Neutral glass: no accent over the picture.
                        Button(localizer.t(L.Library.playFromBeginning), systemImage: "backward.end") {
                            session.restartFromBeginning()
                        }
                        .buttonStyle(.glass)
                    }
                }
                .font(.callout)
                .transition(.opacity)
                .task(id: notice.id) {
                    try? await Task.sleep(for: .seconds(Self.visibleSeconds))
                    session.dismissResumeNotice(notice.id)
                }
            }
        }
        .animation(.smooth(duration: 0.25), value: session.resumeNotice?.id)
    }
}

/// 原文 / 译文 / 双语 / 关闭. Only what the subtitle has can be chosen; on a
/// video with burned subtitles it starts off and says why.
struct SubtitleModePicker: View {
    let session: PlaybackSession
    /// The step of the task still making the subtitles, said instead of "none".
    var inProgress: String? = nil
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        Picker(localizer.t(L.Subtitles.modePicker), selection: Binding(
            get: { session.mode },
            set: { session.select($0) }
        )) {
            ForEach(SubtitleDisplayMode.allCases) { mode in
                Text(SubtitleModePicker.title(mode, localizer: localizer))
                    .tag(mode)
                    .disabled(!session.availability.allows(mode))
            }
        }
        .pickerStyle(.segmented)
        .disabled(!session.canSwitchMode)
        .help(help ?? "")
        .accessibilityLabel(localizer.t(L.Subtitles.modePicker))
        .accessibilityHint(help ?? "")
    }

    /// Only says why the switch is off or starts off; the segments name
    /// themselves.
    private var help: String? {
        if session.subtitleState == .none { return inProgress ?? localizer.t(L.Subtitles.noSubtitleHelp) }
        if session.videoHasBurnedSubtitles { return localizer.t(L.Subtitles.burnedVideoHelp) }
        return nil
    }

    static func title(_ mode: SubtitleDisplayMode, localizer: Localizer) -> String {
        switch mode {
        case .original: return localizer.t(L.Subtitles.modeOriginal)
        case .translation: return localizer.t(L.Subtitles.modeTranslation)
        case .bilingual: return localizer.t(L.Subtitles.modeBilingual)
        case .off: return localizer.t(L.Subtitles.modeOff)
        }
    }
}

/// 画面翻译 and 名词注释: two switches of their own beside the subtitle
/// picker. Each is disabled on a video that has nothing of its kind.
struct SubtitleLayersMenu: View {
    let session: PlaybackSession
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        Menu {
            SubtitleLayerToggles(session: session, localizer: localizer)
        } label: {
            Label(localizer.t(L.Subtitles.layersMenu), systemImage: "text.viewfinder")
        }
        // The toolbar shows only the symbol, so its name is the tooltip;
        // when there is nothing to switch on, the reason is.
        .help(unavailableReason ?? localizer.t(L.Subtitles.layersMenu))
        .accessibilityLabel(localizer.t(L.Subtitles.layersMenu))
        .accessibilityHint(unavailableReason ?? "")
    }

    private var unavailableReason: String? {
        session.canToggleScreenText || session.canToggleGlosses
            ? nil
            : localizer.t(L.Subtitles.layersUnavailableHelp)
    }
}

/// The two switches, as the toolbar menu and the View menu both show them.
struct SubtitleLayerToggles: View {
    let session: PlaybackSession?
    @ObservedObject var localizer: Localizer
    /// The View menu gives them shortcuts; the toolbar menu does not claim
    /// the same keys a second time.
    var showsShortcuts = false

    static let screenTextShortcut: KeyEquivalent = "4"
    static let glossShortcut: KeyEquivalent = "5"

    var body: some View {
        // A layer the video does not have shows unchecked, whatever is remembered.
        Toggle(localizer.t(L.Subtitles.screenTextLayer), isOn: Binding(
            get: { session.map { $0.showsScreenText && $0.canToggleScreenText } ?? false },
            set: { session?.setShowsScreenText($0) }
        ))
        .keyboardShortcut(shortcut(Self.screenTextShortcut))
        .disabled(session?.canToggleScreenText != true)

        Toggle(localizer.t(L.Subtitles.glossLayer), isOn: Binding(
            get: { session.map { $0.showsGlosses && $0.canToggleGlosses } ?? false },
            set: { session?.setShowsGlosses($0) }
        ))
        .keyboardShortcut(shortcut(Self.glossShortcut))
        .disabled(session?.canToggleGlosses != true)
    }

    private func shortcut(_ key: KeyEquivalent) -> KeyboardShortcut? {
        showsShortcuts ? KeyboardShortcut(key, modifiers: [.command, .control]) : nil
    }
}
