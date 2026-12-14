import MoongateRemoteCore
import SwiftUI
import UIKit

/// Picks the file and opens the player at once; the subtitles follow as
/// soon as the Mac sends them. One per screen that can start playback.
@MainActor
@Observable
final class PlaybackLauncher {
    private(set) var isStarting = false
    /// Why this video cannot play, in plain words; nil when it can.
    private(set) var message: String?

    func play(_ item: RemoteItem, model: AppModel, from start: Double? = nil, subtitles cached: RemoteSubtitles? = nil) {
        guard !isStarting else { return }
        message = nil
        switch PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders) {
        case let .unplayable(reason):
            message = Self.explain(reason)
        case let .play(file, soft):
            isStarting = true
            Task {
                defer { isStarting = false }
                // Instant when it is listening; rebinds when the system took
                // the socket away while the app was suspended.
                let bridge = model.bridge
                try? await bridge.start()
                let at = start ?? ResumePolicy.startTime(stored: model.positions.position(for: item.id), duration: item.duration ?? 0)
                // A burned copy already shows its subtitles: drawing them again would double them.
                let controller = PlayerController(
                    item: item, file: file, url: bridge.url(for: file),
                    subtitles: soft ? cached : nil, positions: model.positions,
                    artwork: model.covers.cached(item, width: 640) ?? model.covers.cached(item, width: 1280)
                )
                controller.freshURL = {
                    try? await bridge.start()
                    return bridge.url(for: file)
                }
                if soft, cached == nil, !item.subtitleTracks.isEmpty {
                    controller.loadSubtitles { await model.subtitles(for: item) }
                }
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                PlayerPresenter.shared.present(controller)
                controller.start(at: at)
            }
        }
    }

    /// Plain words: why it cannot play is the Mac's business, not the viewer's.
    static func explain(_ reason: PlaybackChoice.Unplayable) -> String {
        switch reason {
        case .noVideo: return "这个视频在 Mac 上找不到了"
        case .codec, .container: return "这个视频暂时不能在手机上播放"
        }
    }
}
