import AppKit
import MoongateCore
import MoongateStream
import SwiftUI

/// A native picture and transport, a website, or the unavailable-file page.
struct PlayerPage<Info: View>: View {
    let itemID: UUID
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    let playerWindow: PlayerWindowModel
    let appearance: SubtitleOverlayAppearance
    /// The video's information, as the library's inspector shows it.
    @ViewBuilder let info: () -> Info
    @State private var session = PlaybackSession()
    @State private var stream: StreamSession?
    @State private var websiteFailed = false
    @State private var nowPlaying = NowPlayingController()
    @State private var controls = PlayerControlsModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.undoManager) private var undoManager

    private var item: MoongateCore.LibraryItem? { workspace.item(for: itemID) }
    private var files: LibraryWorkspaceModel.FileStatus { workspace.fileStatus(for: itemID) }
    private var isPlayable: Bool { files.videoExists && files.embeddedPlayback.playsHere && files.videoURL != nil }
    /// The open file was replaced (a conversion finished) and the new one is
    /// being checked: the open one stays on screen until the new one opens in
    /// its place, at the same time and speed.
    private var keepsOpenFileWhileChecking: Bool {
        files.videoExists && files.embeddedPlayback == .checking && session.url?.isFileURL == true
            && session.player != nil && !session.failedToOpen
    }

    /// Websites own their input and drawing.
    private var usesNativePlayer: Bool {
        stream?.web == nil && (isPlayable || keepsOpenFileWhileChecking) && !session.failedToOpen && session.player != nil
    }

    var body: some View {
        ZStack {
            if let stream, let web = stream.web {
                StreamWeb(web: web)
                    .safeAreaInset(edge: .bottom) {
                        if websiteFailed {
                            Button(localizer.t(L.Add.reloadWebsite)) {
                                websiteFailed = false
                                stream.loadOriginalPage()
                            }.padding()
                        } else if let cue = session.currentCue, let text = cue.shownTranslation,
                                  session.shownMode == .translation || session.shownMode == .bilingual {
                            Text(text).font(.title3).foregroundStyle(.white).padding(8)
                                .frame(maxWidth: .infinity).background(.black)
                        } else if !stream.message.isEmpty {
                            Text(stream.message).font(.callout).foregroundStyle(.secondary).padding(8)
                        }
                    }
            } else if usesNativePlayer, let player = session.player {
                NativeVideoPlayer(
                    session: session,
                    player: player,
                    appearance: appearance,
                    controls: controls,
                    playbackRequestID: playbackRequestID,
                    playsFromBeginning: playbackRequest?.fromBeginning == true,
                    startSeconds: playbackRequest?.startSeconds,
                    claimSubtitleStart: playbackRequest?.subtitleMatch != nil ? { [weak workspace = workspace] id, identity in
                        workspace?.claimSubtitlePlaybackRequest(id: id, videoIdentity: identity) == true
                    } : nil,
                    onPlaybackRequestHandled: { requestID in
                        DispatchQueue.main.async { workspace.consumePlaybackRequest(id: requestID) }
                    },
                    onFullScreenToggle: { [playerWindow] window in playerWindow.requestFullScreenToggle(in: window) },
                    onClose: { [playerWindow] in playerWindow.close() }
                )
                .overlay { transport }
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Under the title bar's band, but beside the inspector, never
                // under it: the picture and its bar fit the room that is left.
                .ignoresSafeArea(edges: .vertical)
            } else if !session.failedToOpen, isPlayable || (files.videoExists && files.embeddedPlayback == .checking) {
                // Black first: most files open at once, and a spinner would only flash.
                DelayedProgressView(delay: DelayedProgressView.player)
            } else {
                unavailable
            }
            Color.clear
                .allowsHitTesting(false)
                .overlay(alignment: .topLeading) {
                    ResumeNoticeChip(session: session)
                        .padding(Spacing.xl)
                }
                .overlay(alignment: .topTrailing) {
                    PlayerCornerControls(
                        session: session, playerWindow: playerWindow,
                        hasPicture: usesNativePlayer, web: stream?.web != nil, inProgress: subtitlesInProgress?.step
                    )
                    .padding(Spacing.xl)
                }
                // In the corner, above the playback bar.
                .overlay(alignment: .bottomTrailing) { upNext }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Color.black.ignoresSafeArea() }
        // The window's name in the Window menu, Mission Control and the Dock's
        // list; the bar over the picture has no title of its own.
        .navigationTitle(item?.title ?? "")
        .onExitCommand(perform: usesNativePlayer ? nil : leaveOnEscape)
        .inspector(isPresented: Bindable(playerWindow).showsInspector) {
            PlayerInspector(
                session: session, editing: transcriptEditing, screenTextEditing: screenTextEditing,
                subtitlesInProgress: subtitlesInProgress,
                reprocess: workspace.browseItemFacts.canReprocess(itemID)
                    ? { [playerWindow, itemID] in playerWindow.showReprocessOptions(for: itemID) } : nil,
                request: playerWindow.inspectorRequest,
                consumeRequest: { [playerWindow] id in playerWindow.consumeInspectorRequest(id: id) },
                info: info
            )
                .inspectorColumnWidth(
                    min: Layout.inspectorMinWidth, ideal: Layout.inspectorIdealWidth, max: Layout.inspectorMaxWidth
                )
        }
        .focusedSceneValue(\.playbackSession, session)
        .onAppear {
            followSoftwarePlayback()
            syncSession()
            followNowPlaying()
        }
        .onChange(of: files) { syncSession() }
        .onChange(of: playbackRequestID) { handleWebsitePlayback() }
        .onChange(of: subtitleReadIntent) { syncSession() }
        .onChange(of: appearance) { session.setAppearance(appearance) }
        .onChange(of: session.player) { followNowPlaying() }
        .onChange(of: item?.title) { followNowPlaying() }
        .task(id: itemID) { await loadNowPlayingCover() }
        // The window closed, or shows another video: playback stops and its
        // place is saved, so Continue Watching in the main window moves on.
        .onDisappear {
            // A correction's Undo belongs to this page: off it, ⌘Z would
            // change a video no longer on screen.
            undoManager?.removeAllActions(withTarget: session)
            stopStream()
            session.close()
            nowPlaying.stop()
        }
    }

    private var transport: some View {
        GeometryReader { area in
            let inset: CGFloat = area.size.width < 600 ? 12 : 20
            ZStack(alignment: .bottom) {
                if controls.isVisible {
                    PlayerTransportBar(
                        state: PlayerTransportState(
                            isPlaying: session.togglePauses, duration: session.duration,
                            volume: session.volume, isMuted: session.isSilent, speed: session.speed,
                            canStepLines: session.canStepLines, canAirPlay: !session.decodesInSoftware,
                            isFullScreen: controls.isFullScreen, showsTranscript: playerWindow.showsInspector
                        ),
                        clock: session.clock, actions: transportActions, availableWidth: area.size.width,
                        hold: { controls.hold($0, $1, now: ProcessInfo.processInfo.systemUptime) }
                    ) {
                        SubtitleMenu(session: session, inProgress: subtitlesInProgress?.step)
                            .labelStyle(.iconOnly)
                            .menuStyle(.button)
                            .menuIndicator(.hidden)
                    }
                    .environment(\.playerTransportRoutePlayer, session.player)
                    .background {
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { controls.wake(now: ProcessInfo.processInfo.systemUptime) }
                    }
                    .onGeometryChange(for: CGRect.self) { proxy in
                        let rect = proxy.frame(in: .named("playerSurface"))
                        return CGRect(x: rect.minX, y: area.size.height - rect.maxY,
                                      width: rect.width, height: rect.height)
                    } action: { controls.barFrame = $0 }
                    .padding(.bottom, inset)
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .coordinateSpace(name: "playerSurface")
            .allowsHitTesting(controls.isVisible)
            .accessibilityHidden(!controls.isVisible)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: controls.isVisible)
            .onChange(of: controls.isVisible, initial: true) { _, visible in session.showClock(visible) }
        }
    }

    private var transportActions: PlayerTransportActions {
        PlayerTransportActions(
            togglePlayback: session.togglePlayback, skip: session.skip, stepLine: session.stepLine,
            scrub: session.scrub, endScrub: session.endScrub, setVolume: session.setVolume,
            toggleMute: session.toggleMute, setSpeed: session.setSpeed,
            toggleTranscript: { playerWindow.toggleInspector() },
            toggleFullScreen: {
                if let window = playerWindow.window { playerWindow.requestFullScreenToggle(in: window) }
            },
            lineText: { seconds in
                guard let document = session.document, let index = document.cueIndex(at: seconds) else { return nil }
                let cue = document.cues[index]
                let text = session.shownMode.text(for: cue)
                // Subtitles that are off still help to find a place.
                return PlayerTransportText.line(translation: text.translation, original: text.original)
                    ?? PlayerTransportText.line(translation: cue.shownTranslation ?? cue.shownOriginal, original: nil)
            },
            frames: session.previewFrames, pictureSize: session.videoSize,
            pictureHasLine: session.videoHasBurnedSubtitles
        )
    }

    /// Esc leaves full screen first, then closes the window, as ⌘W does.
    private func leaveOnEscape() {
        let window = playerWindow.window ?? NSApp.keyWindow
        switch PlayerEscape.decide(isFullScreen: window?.styleMask.contains(.fullScreen) == true) {
        case .exitFullScreen:
            if let window { playerWindow.requestFullScreenToggle(in: window) }
        case .closeWindow: playerWindow.close()
        }
    }

    // MARK: Up Next

    /// The next video of the row this one came from, once this one is
    /// nearly over. It never plays by itself; clicked, it plays in this window.
    @ViewBuilder
    private var upNext: some View {
        ZStack {
            if session.canOfferUpNext, !controls.manuallyHidden,
               let nextID = browse.upNextItemID, let next = workspace.item(for: nextID) {
                Group {
                    if controls.playerHeight < 400 {
                        Button(localizer.t(L.Playback.upNext), systemImage: "forward.end.fill") {
                            browse.playNext(nextID)
                        }
                        .buttonStyle(.glass)
                        .accessibilityLabel(localizer.t(L.Playback.upNextLabel, next.title))
                        .help(next.title)
                    } else {
                        UpNextCard(
                            title: next.title,
                            coverURL: next.thumbnail.flatMap { URL(string: $0.urlString) },
                            coverFileURL: BrowseModel.coverVideoURL(for: next, in: workspace)
                        ) { browse.playNext(nextID) }
                    }
                }
                    .padding(.trailing, Spacing.xl)
                    .padding(.bottom, (controls.barFrame?.maxY ?? 0) + Spacing.md)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.25), value: session.canOfferUpNext)
    }

    // MARK: Now Playing

    private func followNowPlaying() {
        guard session.player != nil else { return nowPlaying.stop() }
        nowPlaying.follow(session, title: item?.title ?? "")
    }

    /// The cover the library already has on disk; nothing is fetched for it.
    private func loadNowPlayingCover() async {
        guard let item else { return }
        let data = await BrowseModel.cachedCoverData(for: item, in: workspace)
        nowPlaying.setArtwork(data.flatMap(NSImage.init(data:)))
    }

    // MARK: Session

    /// A file the app cannot draw after all goes back to the conversion path,
    /// and background conversions give way while it draws one (TV4).
    private func followSoftwarePlayback() {
        session.onSoftwarePlaybackFailed = { [workspace] identity in workspace.softwarePlaybackFailed(identity) }
        session.onSoftwarePlaybackActivity = { [workspace] active in
            workspace.appModel.queue.softwarePlaybackChanged(active)
        }
    }

    private var subtitleReadIntent: TranscriptFileReads.Intent? {
        workspace.subtitleSource(for: itemID)?.transcriptReadIntent
    }

    private func handleWebsitePlayback() {
        guard let request = playbackRequest, request.subtitleMatch == nil, session.playWebsite(request) else { return }
        DispatchQueue.main.async { workspace.consumePlaybackRequest(id: request.requestID) }
    }

    private func stopStream() {
        guard let previous = stream else { return }
        // Drop the binding before teardown, when WebKit or a stream callback
        // may still report the previous page's time, captions or failure.
        session.useFileCaptions()
        session.attachWebsite(nil)
        stream = nil
        previous.changed = nil
        previous.webFailed = nil
        previous.webTime = nil
        previous.stop()
    }

    private func syncSession() {
        session.setAppearance(appearance)
        session.trackPositions(of: itemID, in: browse.playbackPositions)
        if let item, item.onlinePlayback == true, let url = files.videoURL, !url.isFileURL {
            guard stream?.entry.url != url else { return }
            stopStream()
            let lifetime = session.useStreamCaptions(at: url)
            let live = StreamSession(StreamEntry(id: item.id.uuidString, url: url, title: item.title,
                                                 added: item.createdAt, translation: .local))
            stream = live
            live.changed = { [weak live, weak session] in
                guard let live, let session, session.ownsStreamCaptions(lifetime) else { return }
                let cues = live.cues.map { cue in
                    SubtitleDocument.Cue(start: cue.start, end: cue.end, original: cue.original,
                                         translation: cue.translation)
                }
                let document = cues.isEmpty ? nil : SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: cues)
                session.publishStreamCaptions(document, from: lifetime)
            }
            if live.web != nil {
                session.setVideo(nil, hasBurnedSubtitles: false)
                session.attachWebsite(live)
                websiteFailed = false
                live.webFailed = { [weak session] in
                    guard session?.ownsStreamCaptions(lifetime) == true else { return }
                    websiteFailed = true
                }
                live.webTime = { [weak session] seconds, total, playing, _ in
                    session?.followStreamWebsite(from: lifetime, seconds: seconds, total: total, playing: playing)
                }
                handleWebsitePlayback()
                live.startWeb(at: nil)
            } else {
                session.setVideo(url, hasBurnedSubtitles: false)
                if let playerItem = session.player?.currentItem { live.attach(playerItem) }
            }
            return
        }
        stopStream()
        if keepsOpenFileWhileChecking {
            session.setVideo(
                session.url, hasBurnedSubtitles: files.videoHasBurnedSubtitles,
                decodesInSoftware: session.decodesInSoftware, identity: session.openIdentity
            )
        } else if isPlayable, let url = files.videoURL {
            session.setVideo(
                url, hasBurnedSubtitles: files.videoHasBurnedSubtitles,
                decodesInSoftware: files.embeddedPlayback.decodesInSoftware, identity: PlaybackFileIdentity(url)
            )
        } else {
            session.setVideo(nil, hasBurnedSubtitles: files.videoHasBurnedSubtitles)
        }
        // Old local subtitles on whisper's shortened VAD clock are repaired once, in the background.
        workspace.repairSubtitleClockIfNeeded(itemID: itemID)
        readFileSubtitles()
    }

    private func readFileSubtitles() {
        if let source = workspace.subtitleSource(for: itemID) {
            session.loadSubtitle(
                transcript: source.transcriptReadIntent, screenTextOrigin: ScreenTextOrigin(source),
                screenText: { source.loadScreenText() }
            ) { source.loadResolved() }
        } else {
            session.loadSubtitle(key: "") { nil }
        }
    }

    /// Corrections go through the library; the saved document is shown at
    /// once, on the picture and in the transcript.
    private var transcriptEditing: TranscriptEditing {
        let session = session
        let lifetime = session.captionLifetime
        let intent = subtitleReadIntent
        let read = session.transcriptFileReads.current(matching: intent)
        let edition = session.transcriptFileReads.presentedEdition
        let player = session.player
        let hadPlayer = player != nil
        let workspaceCanEdit = workspace.canEditSubtitles(itemID: itemID)
        let canEdit = session.ownsFileCaptions(lifetime) && read != nil && workspaceCanEdit
        let ownsRead: @MainActor () -> Bool = { [workspace, itemID, weak session, weak player] in
            guard let session, let read, session.ownsFileCaptions(lifetime),
                  (!hadPlayer || player != nil), session.player === player else { return false }
            let current = workspace.subtitleSource(for: itemID)?.transcriptReadIntent
            return session.transcriptFileReads.current(matching: current)?.read == read.read
        }
        // Only a running task or the clock repair is worth waiting for; the
        // other cases have their own notice in the window.
        let lockHelp = TranscriptEditing.lockHelpKey(
            canEdit: canEdit, lock: workspace.screenTextEditLock(itemID: itemID)
        ).map { localizer.t($0) }
        return TranscriptEditing(
            canEdit: canEdit, lockHelp: lockHelp, draftScope: session.transcriptFileReads.presentedDraftScope,
            keepsDraftWhileReading: workspaceCanEdit && edition != nil && edition == intent?.edition,
            ownsRead: ownsRead
        ) { [workspace, itemID] change in
            guard canEdit, let read, ownsRead() else { return }
            workspace.reviseSubtitles(change, itemID: itemID, presented: read.loaded) { result in
                guard ownsRead() else { return }
                switch result {
                case .unchanged: break
                case .saved(let loaded):
                    session.acceptTranscriptCorrection(loaded, after: read.read)
                case .reread:
                    session.recheckTranscriptRead(after: read.read)
                    readFileSubtitles()
                }
            }
        }
    }

    /// Edits of the on-screen translations and the glosses show at once and
    /// are saved through the library in the background.
    private var screenTextEditing: ScreenTextEditing {
        let session = session
        return ScreenTextEditing(lock: workspace.screenTextEditLock(itemID: itemID)) { [workspace, itemID] edit in
            let origin = session.screenTextOrigin
            _ = session.editScreenText(edit) { document in
                await workspace.saveScreenText(document, itemID: itemID, origin: origin)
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

    private var playbackRequest: LibraryWorkspaceModel.PlaybackRequest? {
        guard let request = workspace.playbackRequest, request.itemID == itemID else { return nil }
        // The old player can stay visible while a replacement file is checked.
        if request.subtitleMatch != nil {
            guard isPlayable, let url = files.videoURL, url.isFileURL,
                  session.openIdentity == PlaybackFileIdentity(url) else { return nil }
        }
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
            // The cover is a backdrop here, so it may run under the title bar.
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
                            Button(player.name) { workspace.openVideo(itemID: itemID, with: player) }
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
                    ) { playerWindow.perform(action, on: itemID) }
                }
            }
        }
        .controlSize(.large)
    }
}

/// Why the picture is not in the player window, checked in this order: a conversion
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

/// The next video, offered in the corner of the picture as this one ends: its
/// cover, "Up Next" and its title. A system glass button, as the other
/// controls over the picture are; it plays in the same window.
struct UpNextCard: View {
    let title: String
    let coverURL: URL?
    let coverFileURL: URL?
    let play: () -> Void
    @EnvironmentObject private var localizer: Localizer

    /// How far the thumbnail sits inside the glass on three sides: the glass
    /// button pads a regular-size label 12 pt across and 4 pt down, and the
    /// label adds `Spacing.md` above and below.
    static let thumbnailInset: CGFloat = 12
    /// The glass's corners, concentric with the thumbnail's.
    static let cornerRadius = Radius.thumbnailCard + thumbnailInset

    var body: some View {
        Button(action: play) {
            HStack(spacing: Spacing.lg) {
                thumbnail
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(localizer.t(L.Playback.upNext))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: 220, alignment: .leading)
            }
            .padding(.vertical, Spacing.md)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.roundedRectangle(radius: Self.cornerRadius))
        .accessibilityLabel(localizer.t(L.Playback.upNextLabel, title))
    }

    /// Clipped to rounded corners with its hairline drawn on them, so the line
    /// is whole whatever the cover's shape: a cover that is not 16:9 overflows
    /// the frame. The thumbnail's own square line lies just outside the clip.
    private var thumbnail: some View {
        Color.clear
            .overlay {
                VideoThumbnail(
                    url: coverURL, cornerRadius: 0, placeholderFont: .title3, videoFileURL: coverFileURL
                )
                .padding(-Stroke.hairline)
            }
            .frame(width: Thumbnail.cardWidth, height: Thumbnail.cardHeight)
            .clipShape(.rect(cornerRadius: Radius.thumbnailCard, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.thumbnailCard, style: .continuous)
                    .strokeBorder(.quaternary, lineWidth: Stroke.hairline)
            }
    }
}

/// The player window's one subtitle button: 原文 / 译文 / 双语 / 关闭, and below them
/// 画面翻译 and 名词注释 when the video has them. Only what the subtitle has
/// can be chosen; with nothing to choose the button is off and says why.
struct SubtitleMenu: View {
    let session: PlaybackSession
    /// The step of the task still making the subtitles, said instead of "none".
    var inProgress: String? = nil
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        Menu {
            SubtitleModeChoices(session: session, localizer: localizer)
            if session.canToggleScreenText || session.canToggleGlosses {
                Divider()
                SubtitleLayerToggles(session: session, localizer: localizer, showsOnlyAvailable: true)
            }
            if !session.audioTracks.isEmpty {
                Section(localizer.t(L.Playback.audioTrack)) {
                    ForEach(session.audioTracks, id: \.self) { track in
                        Toggle(track.displayName, isOn: Binding(
                            get: { session.audioTrack == track },
                            set: { if $0 { session.selectAudioTrack(track) } }
                        ))
                    }
                }
            }
        } label: {
            Label(localizer.t(L.Subtitles.modePicker), systemImage: "captions.bubble")
        }
        .disabled(!SubtitleMenu.isEnabled(session))
        // The button shows only the symbol, so its name is the tooltip; when
        // it is off, or starts off, the reason is.
        .help(reason ?? localizer.t(L.Subtitles.modePicker))
        .accessibilityLabel(localizer.t(L.Subtitles.modePicker))
        .accessibilityValue(session.canSwitchMode ? SubtitleMenu.title(session.mode, localizer: localizer) : "")
        .accessibilityHint(reason ?? "")
    }

    /// Something in it can be chosen: a mode of the subtitle, or a layer.
    static func isEnabled(_ session: PlaybackSession) -> Bool {
        session.canSwitchMode || session.canToggleScreenText || session.canToggleGlosses || !session.audioTracks.isEmpty
    }

    private var reason: String? {
        if session.subtitleState == .none, !session.canToggleScreenText {
            return inProgress ?? localizer.t(L.Subtitles.noSubtitleHelp)
        }
        if session.videoHasBurnedSubtitles, session.canSwitchMode { return localizer.t(L.Subtitles.burnedVideoHelp) }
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

/// 原文 / 译文 / 双语 / 关闭 as checkmarked items, in the toolbar's menu and
/// the menu bar's (with ⌃⌘1/2/3/0 there). What the subtitle lacks is greyed out.
struct SubtitleModeChoices: View {
    let session: PlaybackSession?
    @ObservedObject var localizer: Localizer
    var showsShortcuts = false

    static let shortcuts: [(SubtitleDisplayMode, KeyEquivalent)] = [
        (.original, "1"), (.translation, "2"), (.bilingual, "3"), (.off, "0"),
    ]

    var body: some View {
        ForEach(Self.shortcuts, id: \.0) { mode, key in
            Toggle(SubtitleMenu.title(mode, localizer: localizer), isOn: Binding(
                get: { session?.mode == mode },
                set: { if $0 { session?.select(mode) } }
            ))
            .keyboardShortcut(showsShortcuts ? KeyboardShortcut(key, modifiers: [.command, .control]) : nil)
            .disabled(session?.canSwitchMode != true || session?.availability.allows(mode) != true)
        }
    }
}

/// The two switches, as the toolbar's subtitle menu and the menu bar's both show them.
struct SubtitleLayerToggles: View {
    let session: PlaybackSession?
    @ObservedObject var localizer: Localizer
    /// The menu bar gives them shortcuts; the toolbar menu does not claim
    /// the same keys a second time.
    var showsShortcuts = false
    /// The toolbar's menu lists only what the video has; the menu bar keeps
    /// both in place, greyed out.
    var showsOnlyAvailable = false

    static let screenTextShortcut: KeyEquivalent = "4"
    static let glossShortcut: KeyEquivalent = "5"

    var body: some View {
        // A layer the video does not have shows unchecked, whatever is remembered.
        if !showsOnlyAvailable || session?.canToggleScreenText == true {
            Toggle(localizer.t(L.Subtitles.screenTextLayer), isOn: Binding(
                get: { session.map { $0.showsScreenText && $0.canToggleScreenText } ?? false },
                set: { session?.setShowsScreenText($0) }
            ))
            .keyboardShortcut(shortcut(Self.screenTextShortcut))
            .disabled(session?.canToggleScreenText != true)
        }

        if !showsOnlyAvailable || session?.canToggleGlosses == true {
            Toggle(localizer.t(L.Subtitles.glossLayer), isOn: Binding(
                get: { session.map { $0.showsGlosses && $0.canToggleGlosses } ?? false },
                set: { session?.setShowsGlosses($0) }
            ))
            .keyboardShortcut(shortcut(Self.glossShortcut))
            .disabled(session?.canToggleGlosses != true)
        }
    }

    private func shortcut(_ key: KeyEquivalent) -> KeyboardShortcut? {
        showsShortcuts ? KeyboardShortcut(key, modifiers: [.command, .control]) : nil
    }
}
