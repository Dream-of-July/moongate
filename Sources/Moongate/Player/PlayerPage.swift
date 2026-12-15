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
            if isPlayable, let player = session.player {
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
            } else if isPlayable || (files.videoExists && files.embeddedPlayback == .checking) {
                ProgressView()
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

    // MARK: Subtitle switch

    @ToolbarContentBuilder
    private var subtitleTools: some ToolbarContent {
        ToolbarItemGroup {
            SubtitleModePicker(session: session)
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
        return VStack(spacing: Spacing.xl) {
            if LibraryDisplay.showsProgress(processing), let processing {
                ProgressView(value: details?.isProgressIndeterminate == true ? nil : processing.progress)
                    .progressViewStyle(.linear)
                    .tint(details?.isPaused == true ? Color.secondary : Color.accentColor)
                    .frame(width: 280)
            }
            Text(explanation(processing, details))
                .font(.title3.weight(.medium))
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            actions
        }
        .padding(Spacing.xxxl)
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

    private func explanation(
        _ processing: ProcessingSummary?, _ details: LibraryWorkspaceModel.LiveQueueDetails?
    ) -> String {
        // The codec's name means nothing here; the inspector keeps the format.
        if files.videoExists, case .undecodable = files.embeddedPlayback {
            return localizer.t(L.Library.pictureUndecodable)
        }
        if files.videoURL != nil, !files.videoExists, processing?.state == .completed {
            return localizer.t(L.Library.videoMovedDetail)
        }
        if let problem = LibraryDisplay.problemDetail(processing, details: details, localizer: localizer) {
            return problem
        }
        return LibraryDisplay.status(processing, details: details, localizer: localizer).text
    }

    private var actions: some View {
        HStack(spacing: Spacing.lg) {
            if files.videoExists, !files.externalPlayers.isEmpty {
                Menu(localizer.t(L.Library.openWithOtherApp)) {
                    ForEach(files.externalPlayers) { player in
                        Button(player.name) { workspace.openSelectedVideo(with: player) }
                    }
                }
                .menuStyle(.button)
                .fixedSize()
            } else if files.videoExists, files.embeddedPlayback == .unavailable {
                Button(localizer.t(L.Library.openInDefaultApp)) { workspace.play(itemID: itemID) }
            } else if files.videoExists {
                // Nothing installed here can show this picture.
                Button(localizer.t(L.Library.revealInFinder)) { workspace.revealInFinder(itemID: itemID) }
            } else if let action = workspace.primaryAction(for: itemID) {
                Button(
                    LibraryDisplay.actionTitle(
                        action, componentsOutdated: workspace.componentsAreOutdated(for: itemID), localizer: localizer
                    ),
                    systemImage: LibraryDisplay.actionSymbol(action)
                ) { browse.perform(action, on: itemID) }
            }
        }
        .controlSize(.large)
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
        if session.subtitleState == .none { return localizer.t(L.Subtitles.noSubtitleHelp) }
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
