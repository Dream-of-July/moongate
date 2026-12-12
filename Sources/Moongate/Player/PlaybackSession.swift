import AVFoundation
import Combine
import Foundation
import MoongateCore
import Observation

/// One open video: its player, its subtitle and where playback is in it.
/// Owned by the player page; the picture, the soft subtitle, the toolbar
/// switch and the transcript all read from here.
@MainActor
@Observable
final class PlaybackSession {
    enum SubtitleState: Equatable {
        case loading
        case loaded
        /// No subtitle file could be read for this version.
        case none
    }

    private(set) var player: AVPlayer?
    private(set) var url: URL?
    private(set) var document: SubtitleDocument?
    private(set) var subtitleState: SubtitleState = .loading
    private(set) var availability = SubtitleDisplayMode.Availability.none
    private(set) var currentCueIndex: Int?
    private(set) var mode: SubtitleDisplayMode = .off
    /// The played picture already carries subtitles.
    private(set) var videoHasBurnedSubtitles = false
    /// The picture's size once AVFoundation knows it.
    private(set) var videoSize: CGSize?

    /// The subtitle switch only acts on a picture that is on screen and a
    /// subtitle that was read. Without a picture (missing, undecodable or
    /// still being checked) the switch and its menu commands are disabled.
    var canSwitchMode: Bool { player != nil && subtitleState == .loaded }

    var currentCue: SubtitleDocument.Cue? {
        guard let document, let currentCueIndex, document.cues.indices.contains(currentCueIndex) else { return nil }
        return document.cues[currentCueIndex]
    }

    /// Set when the person picked a mode for this video; until then a newly
    /// loaded subtitle may still change the starting mode.
    @ObservationIgnored private var modeWasChosen = false
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private weak var observedPlayer: AVPlayer?
    @ObservationIgnored private var presentationObservation: NSKeyValueObservation?
    @ObservationIgnored private var pauseWhenHidden: AnyCancellable?
    @ObservationIgnored private var subtitleKey: String?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Called when the picture's size becomes known, so the overlay can lay out.
    @ObservationIgnored var onVideoSizeChange: (() -> Void)?

    static let modeKey = "player.subtitleMode"
    static let observerInterval = CMTime(value: 1, timescale: 30)

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: Video

    /// Opens `url` in a new player when it differs from the open one.
    /// `nil` closes the player (the video cannot play here).
    func setVideo(_ url: URL?, hasBurnedSubtitles: Bool) {
        if videoHasBurnedSubtitles != hasBurnedSubtitles {
            videoHasBurnedSubtitles = hasBurnedSubtitles
            if !modeWasChosen { applyInitialMode() }
        }
        guard url != self.url else { return }
        removeTimeObserver()
        presentationObservation = nil
        player?.pause()
        self.url = url
        videoSize = nil
        guard let url else {
            player = nil
            pauseWhenHidden = nil
            return
        }
        let player = AVPlayer(url: url)
        self.player = player
        // Hiding the window keeps the page alive, so it has to stop the sound
        // itself. Playback stays paused when the window returns.
        pauseWhenHidden = NotificationCenter.default
            .publisher(for: MainWindowPresenter.didHide)
            .sink { [weak player] _ in player?.pause() }
        presentationObservation = player.currentItem?.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            Task { @MainActor [weak self] in self?.updateVideoSize(size) }
        }
        addTimeObserver()
    }

    func updateVideoSize(_ size: CGSize) {
        let next: CGSize? = size.width > 0 && size.height > 0 ? size : nil
        guard next != videoSize else { return }
        videoSize = next
        onVideoSizeChange?()
    }

    /// The picture is on screen: follow playback.
    func attachView() {
        addTimeObserver()
    }

    /// The picture left the screen: stop and stop following.
    func detachView() {
        player?.pause()
        removeTimeObserver()
    }

    /// The page is gone. Coming back reads the subtitle again if this read
    /// was cut short, and the next picture view follows playback again.
    func close() {
        // Any unfinished read, including a reload while an older document is
        // still shown, is forgotten so the next appearance starts it again.
        if loadTask != nil { subtitleKey = nil }
        loadTask?.cancel()
        loadTask = nil
        detachView()
    }

    private func addTimeObserver() {
        guard let player, timeObserver == nil else { return }
        observedPlayer = player
        timeObserver = player.addPeriodicTimeObserver(forInterval: Self.observerInterval, queue: .main) { [weak self] time in
            // Delivered on the main queue, as requested above.
            MainActor.assumeIsolated {
                self?.updateTime(time.seconds)
            }
        }
    }

    private func removeTimeObserver() {
        if let timeObserver, let observedPlayer {
            observedPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        observedPlayer = nil
    }

    var isObservingTime: Bool { timeObserver != nil }

    // MARK: Time

    /// Moves the current cue; it changes only when another cue starts or ends.
    func updateTime(_ seconds: Double) {
        let next = document?.cueIndex(at: seconds)
        if next != currentCueIndex { currentCueIndex = next }
    }

    /// Jumps exactly to `seconds`, not to the nearest key frame.
    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let target = max(0, seconds)
        updateTime(target)
        player?.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    func seek(toCue index: Int) {
        guard let document, document.cues.indices.contains(index) else { return }
        seek(to: document.cues[index].start)
        // A cue that starts where the previous one ends must win the boundary.
        if currentCueIndex != index, document.cues[index].end > document.cues[index].start {
            currentCueIndex = index
        }
    }

    // MARK: Subtitle

    /// Reads the subtitle off the main thread when `key` (the version and its
    /// subtitle files) changed. `load` must not touch the main actor.
    func loadSubtitle(key: String, _ load: @escaping @Sendable () -> SubtitleDocument?) {
        guard key != subtitleKey else { return }
        subtitleKey = key
        loadTask?.cancel()
        if document == nil { subtitleState = .loading }
        loadTask = Task { [weak self] in
            let document = await Task.detached(priority: .userInitiated) { load() }.value
            guard !Task.isCancelled else { return }
            self?.loadTask = nil
            self?.setDocument(document)
        }
    }

    func setDocument(_ document: SubtitleDocument?) {
        self.document = document
        subtitleState = document == nil ? .none : .loaded
        availability = SubtitleDisplayMode.Availability(document)
        if modeWasChosen, availability.allows(mode) {
            // Keep what the person chose.
        } else {
            modeWasChosen = false
            applyInitialMode()
        }
        let time = player?.currentTime().seconds ?? 0
        currentCueIndex = document?.cueIndex(at: time.isFinite ? time : 0)
    }

    /// The person's choice; remembered for the next video.
    func select(_ mode: SubtitleDisplayMode) {
        guard availability.allows(mode) else { return }
        modeWasChosen = true
        self.mode = mode
        defaults.set(mode.rawValue, forKey: Self.modeKey)
    }

    var rememberedMode: SubtitleDisplayMode? {
        defaults.string(forKey: Self.modeKey).flatMap(SubtitleDisplayMode.init(rawValue:))
    }

    private func applyInitialMode() {
        mode = SubtitleDisplayMode.initial(
            remembered: rememberedMode,
            availability: availability,
            videoHasBurnedSubtitles: videoHasBurnedSubtitles
        )
    }
}
