import MoongateRemoteCore
import SwiftUI
import UIKit

/// Picks the file, fetches the subtitles and opens the player. One per
/// screen that can start playback.
@MainActor
@Observable
final class PlaybackLauncher {
    private(set) var isStarting = false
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
                var subs: RemoteSubtitles? = nil
                if soft {
                    if let cached { subs = cached } else { subs = await model.subtitles(for: item) }
                }
                let at = start ?? ResumePolicy.startTime(stored: model.positions.position(for: item.id), duration: item.duration ?? 0)
                let controller = PlayerController(
                    item: item, file: file, url: model.bridge.url(for: file),
                    subtitles: subs, positions: model.positions,
                    artwork: model.covers.cached(item, width: 640) ?? model.covers.cached(item, width: 1280)
                )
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
