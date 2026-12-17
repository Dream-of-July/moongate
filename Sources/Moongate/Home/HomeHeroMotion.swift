import AVFoundation
import AppKit
import SwiftUI

/// When the home page's large picture moves, as on a TV app: the video shown
/// plays silently for a while, then the next one comes. The same rules as
/// the phone's (`HeroPreviewPolicy` in the companion).
enum HomeHeroMotion {
    /// How long the picture rests before the video starts.
    static let delay: Double = 1.5
    /// How long the video plays before the picture settles again.
    static let length: Double = 30
    /// How long a picture stays when it does not move, before the next.
    static let stillDwell: Double = 8

    static func plays(
        hasFile: Bool, isWindowActive: Bool, reducesMotion: Bool, isLowPower: Bool, isPlayingSomething: Bool
    ) -> Bool {
        hasFile && isWindowActive && !reducesMotion && !isLowPower && !isPlayingSomething
    }

    /// The pictures turn by themselves only while nobody has turned them
    /// this visit, the pointer and the keyboard are elsewhere, nothing plays,
    /// motion is welcome and VoiceOver is off: Play never changes video under
    /// the pointer, the keyboard or VoiceOver.
    static func advances(
        touched: Bool, isHovered: Bool, isFocused: Bool, reducesMotion: Bool, voiceOver: Bool,
        isPlayingSomething: Bool, pages: Int
    ) -> Bool {
        pages > 1 && !touched && !isHovered && !isFocused && !reducesMotion && !voiceOver && !isPlayingSomething
    }

    /// Where watching would pick up, else a sixth of the way in, past most
    /// openings; a short video from its start.
    static func startTime(resume: Double?, duration: Double) -> Double {
        if let resume, resume > 0, duration <= 0 || resume < duration - length { return resume }
        guard duration > 120 else { return 0 }
        return (duration / 6).rounded()
    }
}

/// The silent video in the large picture. One at a time; `stop` lets it go.
@MainActor
@Observable
final class HeroVideoPreview {
    private(set) var player: AVPlayer?
    private(set) var isPlaying = false
    /// The layer has a frame to show: the picture under it may give way.
    var hasFrame = false
    private(set) var isSettling = false
    var isShowing: Bool { player != nil && isPlaying && hasFrame && !isSettling }

    @ObservationIgnored private var observation: NSKeyValueObservation?

    func start(url: URL, at seconds: Double) {
        stop()
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        item.preferredForwardBufferDuration = 4
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        observation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let playing = player.timeControlStatus == .playing
            Task { @MainActor in self?.isPlaying = playing }
        }
        self.player = player
        // The nearest key frame: it moves at once.
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity)
        player.play()
    }

    /// Fades back to the picture; `stop` ends it.
    func settle() { isSettling = true }

    func stop() {
        observation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
        hasFrame = false
        isSettling = false
    }
}

/// The preview over the large picture, filling it as the picture does.
struct HeroVideoLayer: View {
    let preview: HeroVideoPreview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let player = preview.player {
            PlayerLayerView(player: player) { preview.hasFrame = $0 }
                .opacity(preview.isShowing ? 1 : 0)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.6), value: preview.isShowing)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer
    let ready: (Bool) -> Void

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.player = player
        view.ready = ready
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.ready = ready
    }

    final class LayerView: NSView {
        let playerLayer = AVPlayerLayer()
        var ready: ((Bool) -> Void)?
        private var observation: NSKeyValueObservation?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            playerLayer.videoGravity = .resizeAspectFill
            layer = playerLayer
            observation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                let ready = layer.isReadyForDisplay
                Task { @MainActor in self?.ready?(ready) }
            }
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
