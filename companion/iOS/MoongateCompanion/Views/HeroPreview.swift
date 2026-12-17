import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit

/// The featured video moving behind its page: silent, from where watching
/// would pick up, for half a minute, then the picture again. When it may
/// run is `HeroPreviewPolicy`'s; this only plays it.
@MainActor
@Observable
final class HeroPreviewPlayer {
    private(set) var player: AVPlayer?
    /// Width over height of the video's frames, once known.
    private(set) var aspect: CGFloat?
    private(set) var isPlaying = false
    /// The layer has a frame to show: the picture under it may give way.
    var hasFrame = false
    /// Fading back to the picture before it stops.
    private(set) var isSettling = false
    var isShowing: Bool { player != nil && isPlaying && hasFrame && aspect != nil && !isSettling }

    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    func start(url: URL, at seconds: Double) {
        stop()
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        // A few seconds ahead: a preview never fills the link with minutes of 4K.
        item.preferredForwardBufferDuration = 4
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        observations = [
            item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
                let size = item.presentationSize
                guard size.width > 0, size.height > 0 else { return }
                onMainActor { self?.aspect = size.width / size.height }
            },
            player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
                let playing = player.timeControlStatus == .playing
                onMainActor { self?.isPlaying = playing }
            },
        ]
        self.player = player
        // The nearest key frame: the picture moves at once rather than after
        // decoding up to the exact second.
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity)
        player.play()
    }

    /// Fades back to the picture; `stop` ends it.
    func settle() { isSettling = true }

    func stop() {
        isSettling = false
        observations = []
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        aspect = nil
        isPlaying = false
        hasFrame = false
    }
}

private func onMainActor(_ body: @escaping @MainActor () -> Void) {
    Task { @MainActor in body() }
}

/// The moving video, cropped like the picture it covers (`FocusedFill`), so
/// the page does not shift when one gives way to the other.
struct HeroPreviewLayer: View {
    let preview: HeroPreviewPlayer
    let focus: UnitPoint

    var body: some View {
        if let player = preview.player {
            GeometryReader { geo in
                let box = geo.size
                let aspect = preview.aspect ?? 16 / 9
                let width = max(box.width, box.height * aspect)
                let height = width / max(aspect, 0.01)
                let left = min(max(focus.x * width - box.width / 2, 0), width - box.width)
                let top = min(max(focus.y * height - box.height / 2, 0), height - box.height)
                PlayerLayerView(player: player) { preview.hasFrame = $0 }
                    .frame(width: width, height: height)
                    .offset(x: -left, y: -top)
            }
            .opacity(preview.isShowing ? 1 : 0)
            .animation(.easeInOut(duration: 0.6), value: preview.isShowing)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    let ready: (Bool) -> Void

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.videoGravity = .resize
        view.playerLayer.player = player
        view.ready = ready
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.ready = ready
    }

    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var ready: ((Bool) -> Void)?
        private var observation: NSKeyValueObservation?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            observation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                let ready = layer.isReadyForDisplay
                Task { @MainActor in self?.ready?(ready) }
            }
        }

        required init?(coder: NSCoder) { nil }
    }
}
