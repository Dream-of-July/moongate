import MoongateCore
import SwiftUI

/// One video on the whole page. What cannot play here shows its cover, one
/// sentence, and the button that helps.
struct PlayerPage: View {
    let itemID: UUID
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    @EnvironmentObject private var localizer: Localizer

    private var item: MoongateCore.LibraryItem? { workspace.item(for: itemID) }
    private var files: LibraryWorkspaceModel.FileStatus { workspace.fileStatus(for: itemID) }

    var body: some View {
        Group {
            if files.videoExists, files.embeddedPlayback == .supported, let url = files.videoURL {
                NativeVideoPlayer(
                    url: url,
                    playbackRequestID: playbackRequestID,
                    onPlaybackRequestHandled: { requestID in
                        DispatchQueue.main.async { workspace.consumePlaybackRequest(id: requestID) }
                    }
                )
            } else if files.videoExists, files.embeddedPlayback == .checking {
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
    }

    private var playbackRequestID: UUID? {
        guard let request = workspace.playbackRequest, request.itemID == itemID else { return nil }
        return request.requestID
    }

    // MARK: Not playable here

    private var unavailable: some View {
        let processing = workspace.processing(for: itemID)
        let details = workspace.queueDetails(for: itemID)
        return VStack(spacing: Spacing.xl) {
            if LibraryDisplay.showsProgress(processing), let processing {
                ProgressView(value: processing.progress)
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
        if files.videoExists, case .undecodable(let codec) = files.embeddedPlayback {
            return codec.map { localizer.t(L.Library.pictureUndecodableCodec, $0) }
                ?? localizer.t(L.Library.pictureUndecodable)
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
                    LibraryDisplay.actionTitle(action, localizer: localizer),
                    systemImage: LibraryDisplay.actionSymbol(action)
                ) { browse.perform(action, on: itemID) }
            }
        }
        .controlSize(.large)
    }
}
