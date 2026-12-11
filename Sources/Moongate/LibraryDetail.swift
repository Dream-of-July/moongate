import AppKit
import AVFoundation
import AVKit
import Combine
import MoongateCore
import SwiftUI

/// The detail column and its toolbar. The toolbar always shows the same
/// buttons; without a selection they are disabled instead of removed, so
/// nothing shifts when the selection changes.
struct LibraryDetailColumn: View {
    @ObservedObject var workspace: LibraryWorkspaceModel
    let requestTrash: (UUID) -> Void
    @EnvironmentObject private var localizer: Localizer

    init(workspace: LibraryWorkspaceModel, requestTrash: @escaping (UUID) -> Void) {
        self.workspace = workspace
        self.requestTrash = requestTrash
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { toolbarContent }
    }

    @ViewBuilder
    private var content: some View {
        if let item = workspace.selectedItem {
            LibraryDetailView(
                item: item,
                processing: workspace.selectedProcessing,
                details: workspace.queueDetails(for: item.id),
                files: workspace.selectedFiles,
                workspace: workspace,
                requestTrash: requestTrash
            )
        } else if let problem = workspace.accessProblem {
            LibraryAccessProblemView(
                problem: problem,
                updater: workspace.updater,
                checkForUpdates: { workspace.checkForUpdates() },
                retry: { workspace.retryOpeningLibrary() },
                showInFinder: { workspace.showLibraryFileInFinder() }
            )
        } else if workspace.isLoaded, workspace.isLibraryEmpty, workspace.unreadableItemCount > 0 {
            LibraryUnreadableItemsView(
                count: workspace.unreadableItemCount,
                updater: workspace.updater,
                checkForUpdates: { workspace.checkForUpdates() },
                showInFinder: { workspace.showLibraryFileInFinder() }
            )
        } else if workspace.isLoaded, workspace.isLibraryEmpty {
            emptyLibrary
        } else {
            ContentUnavailableView(
                localizer.t(L.Library.chooseVideoOrNewDownload),
                systemImage: "play.rectangle",
                description: Text(localizer.t(L.Library.chooseVideoDetail))
            )
        }
    }

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label(localizer.t(L.Library.emptyLibraryTitle), systemImage: "arrow.down.circle")
        } description: {
            Text(localizer.t(L.Library.emptyLibraryDetail))
        } actions: {
            Button(localizer.t(L.Library.newDownload)) {
                workspace.requestNewDownload()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Text(localizer.t(L.Library.pasteHint))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // 只放高频的分享与检查器；在访达中显示、置顶、移出资料库在「更多」菜单、右键菜单和检查器里。
        ToolbarItemGroup(placement: .primaryAction) {
            shareControl
            inspectorButton
        }
    }

    @ViewBuilder
    private var shareControl: some View {
        if let url = workspace.selectedFiles.revealURL {
            ShareLink(item: url) {
                Label(localizer.t(L.Library.share), systemImage: "square.and.arrow.up")
            }
            .help(localizer.t(L.Library.share))
        } else {
            Button {
            } label: {
                Label(localizer.t(L.Library.share), systemImage: "square.and.arrow.up")
            }
            .help(localizer.t(L.Library.share))
            .disabled(true)
        }
    }

    private var inspectorButton: some View {
        let title = workspace.showInspector
            ? localizer.t(L.Library.hideInspector)
            : localizer.t(L.Library.showInspector)
        return Button {
            workspace.toggleInspector()
        } label: {
            Label(title, systemImage: "sidebar.trailing")
        }
        .help(title)
    }
}

/// One selected video: the player or poster, its title once, where it
/// stands, and the single action that moves it forward.
struct LibraryDetailView: View {
    let item: MoongateCore.LibraryItem
    let processing: ProcessingSummary?
    let details: LibraryWorkspaceModel.LiveQueueDetails?
    let files: LibraryWorkspaceModel.FileStatus
    @ObservedObject var workspace: LibraryWorkspaceModel
    let requestTrash: (UUID) -> Void
    @EnvironmentObject private var localizer: Localizer

    init(
        item: MoongateCore.LibraryItem,
        processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?,
        files: LibraryWorkspaceModel.FileStatus,
        workspace: LibraryWorkspaceModel,
        requestTrash: @escaping (UUID) -> Void
    ) {
        self.item = item
        self.processing = processing
        self.details = details
        self.files = files
        self.workspace = workspace
        self.requestTrash = requestTrash
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                LibraryStageView(
                    item: item,
                    processing: processing,
                    details: details,
                    files: files,
                    workspace: workspace
                )
                header
                if let processing, LibraryDisplay.showsProgress(processing) {
                    progressBlock(processing)
                }
                if let problem {
                    problemBlock(problem)
                }
                actionBar
            }
            .frame(maxWidth: 920, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    private var status: LibraryStatusLine {
        if isFileMissing {
            return LibraryStatusLine(
                text: localizer.t(L.Library.videoMoved),
                symbol: "questionmark.folder",
                tone: .warning
            )
        }
        return LibraryDisplay.status(processing, details: details, localizer: localizer)
    }

    /// A finished video whose file is no longer where it was saved.
    private var isFileMissing: Bool {
        processing?.state == .completed && files.videoURL != nil && !files.videoExists
    }

    private var problem: String? {
        if isFileMissing {
            return localizer.t(L.Library.videoMovedDetail)
        }
        return LibraryDisplay.problemDetail(processing, details: details, localizer: localizer)
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title)
                .font(.title2.weight(.semibold))
                .lineLimit(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            LibraryStatusLabel(status: status)
                .font(.callout)
            if !facts.isEmpty {
                Text(facts)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Site and date on one quiet line.
    private var facts: String {
        var parts: [String] = []
        if let site = LibraryDisplay.sourceSite(item) {
            parts.append(site)
        }
        parts.append(item.createdAt.formatted(date: .abbreviated, time: .omitted))
        if processing?.state == .completed, let format = LibraryDisplay.videoFormat(item) {
            parts.append(format)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Progress

    private func progressBlock(_ processing: ProcessingSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: processing.progress)
                .progressViewStyle(.linear)
                .tint(details?.isPaused == true ? Color.secondary : Color.accentColor)
            HStack {
                Text(LibraryDisplay.percentText(processing))
                    .monospacedDigit()
                Spacer(minLength: 12)
                if details?.isPaused != true, details?.isWaitingForSlot != true {
                    Text(LibraryDisplay.liveDetail(details, localizer: localizer))
                        .lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.text)
        .accessibilityValue(LibraryDisplay.percentText(processing))
    }

    // MARK: Problem

    private func problemBlock(_ text: String) -> some View {
        Label {
            Text(text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }

    // MARK: Actions

    /// The built-in player already has its own play control, so a finished
    /// video it can show gets no second, prominent Play button. One it cannot
    /// show gets the other apps instead.
    private var visiblePrimaryAction: LibraryWorkspaceModel.ItemAction? {
        guard let action = workspace.primaryAction(for: item.id) else { return nil }
        if action == .play, files.videoExists, files.embeddedPlayback != .unavailable {
            return nil
        }
        return action
    }

    @ViewBuilder
    private var externalPlayerMenu: some View {
        if files.videoExists, !files.externalPlayers.isEmpty {
            Menu(localizer.t(L.Library.openWithOtherApp)) {
                ForEach(files.externalPlayers) { player in
                    Button(player.name) { workspace.openSelectedVideo(with: player) }
                }
            }
            .menuStyle(.button)
            .fixedSize()
        }
    }

    private var actionBar: some View {
        let playsFirst = workspace.primaryAction(for: item.id) == .play
        return HStack(spacing: 10) {
            Group {
                if let action = visiblePrimaryAction {
                    Button {
                        workspace.perform(action, itemID: item.id)
                    } label: {
                        Label(
                            LibraryDisplay.actionTitle(action, localizer: localizer),
                            systemImage: LibraryDisplay.actionSymbol(action)
                        )
                    }
                } else if playsFirst {
                    externalPlayerMenu
                }
            }
            .buttonStyle(.borderedProminent)
            if !playsFirst {
                externalPlayerMenu
            }
            if processing?.state == .cancelling {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }

            Menu {
                LibraryItemMenu(
                    itemID: item.id,
                    workspace: workspace,
                    includesPrimaryAction: false,
                    requestTrash: requestTrash
                )
            } label: {
                Label(localizer.t(L.Library.more), systemImage: "ellipsis.circle")
            }
            .fixedSize()
            .help(localizer.t(L.Library.more))

            Spacer(minLength: 0)
        }
        .controlSize(.large)
    }
}

/// The 16:9 area at the top of the detail. A finished video plays here; a
/// video that is still on its way shows its poster with the current stage
/// and progress.
struct LibraryStageView: View {
    let item: MoongateCore.LibraryItem
    let processing: ProcessingSummary?
    let details: LibraryWorkspaceModel.LiveQueueDetails?
    let files: LibraryWorkspaceModel.FileStatus
    @ObservedObject var workspace: LibraryWorkspaceModel
    @EnvironmentObject private var localizer: Localizer

    init(
        item: MoongateCore.LibraryItem,
        processing: ProcessingSummary?,
        details: LibraryWorkspaceModel.LiveQueueDetails?,
        files: LibraryWorkspaceModel.FileStatus,
        workspace: LibraryWorkspaceModel
    ) {
        self.item = item
        self.processing = processing
        self.details = details
        self.files = files
        self.workspace = workspace
    }

    private var playbackRequestID: UUID? {
        guard let request = workspace.playbackRequest, request.itemID == item.id else {
            return nil
        }
        return request.requestID
    }

    var body: some View {
        stage
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .background(Color.black.opacity(0.85))
            .clipShape(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
                    .strokeBorder(.quaternary, lineWidth: Stroke.hairline)
            )
    }

    @ViewBuilder
    private var stage: some View {
        if files.videoExists, files.embeddedPlayback == .supported, let url = files.videoURL {
            NativeVideoPlayer(
                url: url,
                playbackRequestID: playbackRequestID,
                onPlaybackRequestHandled: { requestID in
                    DispatchQueue.main.async {
                        workspace.consumePlaybackRequest(id: requestID)
                    }
                }
            )
        } else {
            poster
        }
    }

    private var poster: some View {
        ZStack {
            VideoThumbnail(
                url: item.thumbnail.flatMap { URL(string: $0.urlString) },
                cornerRadius: 0,
                placeholderFont: .largeTitle
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if files.videoExists, files.embeddedPlayback == .unavailable {
                externalPlayButton
            }
        }
        .overlay(alignment: .bottomLeading) {
            if let caption {
                captionBadge(caption)
                    .padding(14)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(caption?.text ?? localizer.t(L.Library.previewUnavailableAccessibility))
    }

    /// A video in a container that the built-in player does not open.
    private var externalPlayButton: some View {
        Button {
            workspace.play(itemID: item.id)
        } label: {
            Image(systemName: "play.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 68, height: 68)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .help(localizer.t(L.Library.openInDefaultApp))
        .accessibilityLabel(localizer.t(L.Library.openInDefaultApp))
    }

    /// What the poster says about the item, if anything needs saying.
    private var caption: LibraryStatusLine? {
        if files.videoExists {
            guard case .undecodable(let codec) = files.embeddedPlayback else { return nil }
            return LibraryStatusLine(
                text: codec.map { localizer.t(L.Library.pictureUndecodableCodec, $0) }
                    ?? localizer.t(L.Library.pictureUndecodable),
                symbol: "eye.slash",
                tone: .warning
            )
        }
        if processing?.state == .completed {
            guard files.videoURL != nil else { return nil }
            return LibraryStatusLine(
                text: localizer.t(L.Library.videoMoved),
                symbol: "questionmark.folder",
                tone: .warning
            )
        }
        // While a task runs, the header's status and progress bar below the
        // stage already say where it stands.
        guard let processing, !LibraryDisplay.showsProgress(processing) else { return nil }
        return LibraryDisplay.status(processing, details: details, localizer: localizer)
    }

    private func captionBadge(_ line: LibraryStatusLine) -> some View {
        Label {
            Text(line.text)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: line.symbol)
                .accessibilityHidden(true)
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }
}

/// AVKit's player with the system controls. It stops when the view goes
/// away or the main window is hidden, and an explicit Play request starts
/// playback exactly once.
struct NativeVideoPlayer: NSViewRepresentable {
    let url: URL
    let playbackRequestID: UUID?
    let onPlaybackRequestHandled: (UUID) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let playerView = AVPlayerView()
        playerView.controlsStyle = .floating
        playerView.videoGravity = .resizeAspect
        context.coordinator.load(
            url,
            into: playerView,
            playbackRequestID: playbackRequestID,
            onPlaybackRequestHandled: onPlaybackRequestHandled
        )
        return playerView
    }

    func updateNSView(_ playerView: AVPlayerView, context: Context) {
        context.coordinator.load(
            url,
            into: playerView,
            playbackRequestID: playbackRequestID,
            onPlaybackRequestHandled: onPlaybackRequestHandled
        )
    }

    static func dismantleNSView(_ playerView: AVPlayerView, coordinator: Coordinator) {
        playerView.player?.pause()
        playerView.player = nil
        coordinator.unload()
    }

    final class Coordinator {
        private var loadedURL: URL?
        private var handledPlaybackRequestID: UUID?
        private var pauseWhenHidden: AnyCancellable?

        func load(
            _ url: URL,
            into playerView: AVPlayerView,
            playbackRequestID: UUID?,
            onPlaybackRequestHandled: (UUID) -> Void
        ) {
            if loadedURL != url {
                loadedURL = url
                let player = AVPlayer(url: url)
                playerView.player = player
                // Hiding the window keeps this view alive, so it has to stop the
                // sound itself. Playback stays paused when the window returns.
                pauseWhenHidden = NotificationCenter.default
                    .publisher(for: MainWindowPresenter.didHide)
                    .sink { [weak player] _ in player?.pause() }
            }
            if let playbackRequestID, handledPlaybackRequestID != playbackRequestID {
                handledPlaybackRequestID = playbackRequestID
                playerView.player?.play()
                onPlaybackRequestHandled(playbackRequestID)
            }
        }

        func unload() {
            loadedURL = nil
            pauseWhenHidden = nil
        }
    }
}
