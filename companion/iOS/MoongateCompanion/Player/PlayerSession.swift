import AVFoundation
import AVKit
import MediaPlayer
import MoongateRemoteCore
import SwiftUI
import UIKit

/// What the subtitle layer draws, updated from the player's clock.
@MainActor
@Observable
final class SubtitleOverlayModel {
    var lines: [SubtitleLine] = []
    /// The picture as drawn inside the player view, in points.
    var videoRect: CGRect = .zero
}

/// One playback: the system player presented full screen, subtitles drawn in
/// its content overlay, and the position saved as it plays. Kept alive while
/// Picture in Picture runs after the player screen closes.
@MainActor
final class PlayerSession: NSObject, AVPlayerViewControllerDelegate {
    private(set) static var current: PlayerSession?

    let item: RemoteItem
    let file: RemoteFile
    let player: AVPlayer
    let controller = AVPlayerViewController()
    private let subtitles: RemoteSubtitles?
    private let mode: SubtitleMode
    private let positions: PositionStore
    private let overlay = SubtitleOverlayModel()
    private var timeObserver: Any?
    private var videoBoundsObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private var lastSaved = Date.distantPast
    private var isPresented = false
    private var isInPictureInPicture = false
    var onFailure: ((String) -> Void)?

    init(item: RemoteItem, file: RemoteFile, url: URL, subtitles: RemoteSubtitles?, mode: SubtitleMode, positions: PositionStore) {
        self.item = item
        self.file = file
        self.subtitles = subtitles
        self.mode = mode
        self.positions = positions
        let asset = AVURLAsset(url: url)
        let playerItem = AVPlayerItem(asset: asset)
        // A few seconds ahead is enough on a direct path and keeps a relay
        // from buffering minutes of 4K before the first frame.
        playerItem.preferredForwardBufferDuration = 8
        playerItem.externalMetadata = Self.metadata(for: item)
        player = AVPlayer(playerItem: playerItem)
        player.allowsExternalPlayback = false
        super.init()
        controller.player = player
        controller.delegate = self
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.updatesNowPlayingInfoCenter = true
        controller.modalPresentationStyle = .fullScreen
        installOverlay()
        observe()
    }

    /// Presents the player from the app's front screen and starts playing.
    func present(startAt: Double?) {
        Self.current?.end()
        Self.current = self
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        if let startAt {
            player.currentItem?.seek(to: CMTime(seconds: startAt, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
        }
        guard let presenter = Self.topViewController() else { return }
        isPresented = true
        presenter.present(controller, animated: true) { [weak self] in
            self?.player.play()
        }
    }

    // MARK: Overlay

    private func installOverlay() {
        guard let content = controller.contentOverlayView else { return }
        let host = UIHostingController(rootView: SubtitleOverlayView(model: overlay))
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.frame = content.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.sizingOptions = []
        controller.addChild(host)
        content.addSubview(host.view)
        host.didMove(toParent: controller)
    }

    private func observe() {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        videoBoundsObservation = controller.observe(\.videoBounds, options: [.initial, .new]) { [weak self] controller, _ in
            let rect = controller.videoBounds
            MainActor.assumeIsolated { self?.overlay.videoRect = rect }
        }
        statusObservation = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            MainActor.assumeIsolated {
                self?.onFailure?("播放中断了，请稍后再试")
            }
        }
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        let lines = subtitles?.cue(at: seconds).map { mode.lines(for: $0) } ?? []
        if lines != overlay.lines { overlay.lines = lines }
        // Save every 5 s while playing, so a crash or a swipe away keeps it.
        if player.timeControlStatus == .playing, Date().timeIntervalSince(lastSaved) > 5 {
            savePosition()
        }
    }

    private func savePosition() {
        lastSaved = Date()
        guard let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 else { return }
        positions.record(itemID: item.id, seconds: player.currentTime().seconds, duration: duration)
    }

    /// Stops playback and lets go of everything.
    func end() {
        savePosition()
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        videoBoundsObservation = nil
        statusObservation = nil
        if Self.current === self { Self.current = nil }
    }

    // MARK: AVPlayerViewControllerDelegate

    nonisolated func playerViewController(_ playerViewController: AVPlayerViewController, willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        coordinator.animate(alongsideTransition: nil) { context in
            guard !context.isCancelled else { return }
            MainActor.assumeIsolated {
                self.isPresented = false
                // Picture in Picture keeps playing after the screen closes.
                if !self.isInPictureInPicture { self.end() }
            }
        }
    }

    nonisolated func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated { isInPictureInPicture = true }
    }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated {
            isInPictureInPicture = false
            if !isPresented { end() }
        }
    }

    nonisolated func playerViewController(_ playerViewController: AVPlayerViewController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            guard !isPresented, let presenter = Self.topViewController() else { return completionHandler(true) }
            isPresented = true
            presenter.present(controller, animated: true) { completionHandler(true) }
        }
    }

    // MARK: Helpers

    private static func metadata(for item: RemoteItem) -> [AVMetadataItem] {
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = item.title as NSString
        title.extendedLanguageTag = "und"
        return [title]
    }

    static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

/// Subtitles drawn like the Mac's: white with a thin black outline, the
/// translation above the original, sized from the picture height.
struct SubtitleOverlayView: View {
    let model: SubtitleOverlayModel

    var body: some View {
        GeometryReader { geo in
            let rect = model.videoRect.isEmpty ? CGRect(origin: .zero, size: geo.size) : model.videoRect
            let height = Double(rect.height)
            ZStack(alignment: .bottom) {
                Color.clear
                VStack(spacing: height * 0.006) {
                    ForEach(Array(model.lines.enumerated()), id: \.offset) { _, line in
                        OutlinedText(
                            text: line.text,
                            size: SubtitleLine.fontSize(role: line.role, pictureHeight: height),
                            outline: SubtitleLine.outlineWidth(pictureHeight: height),
                            opacity: line.role == .main ? 0.96 : 0.8
                        )
                    }
                }
                .frame(maxWidth: rect.width * 0.95)
                .padding(.bottom, height * 0.04)
            }
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Copies of the glyphs around a circle make the outline, faded as one layer
/// so overlaps do not darken.
struct OutlinedText: View {
    let text: String
    let size: Double
    let outline: Double
    let opacity: Double

    var body: some View {
        let label = Text(text)
            .font(.system(size: size, weight: .medium))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        ZStack {
            ZStack {
                ForEach(0..<8, id: \.self) { i in
                    let angle = Double(i) / 8 * 2 * .pi
                    label.foregroundStyle(.black).offset(x: cos(angle) * outline, y: sin(angle) * outline)
                }
            }
            .compositingGroup()
            label.foregroundStyle(.white)
        }
        .opacity(opacity)
    }
}
