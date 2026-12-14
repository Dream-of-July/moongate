import AVFoundation
import AVKit
import MediaPlayer
import MoongateRemoteCore
import UIKit

/// How big the subtitles are drawn, relative to the Mac's size.
enum SubtitleSize: String, CaseIterable, Identifiable {
    case small, standard, large
    var id: String { rawValue }
    var scale: Double {
        switch self {
        case .small: return 0.8
        case .standard: return 1
        case .large: return 1.25
        }
    }

    var label: String {
        switch self {
        case .small: return "小"
        case .standard: return "标准"
        case .large: return "大"
        }
    }
}

/// The subtitle choices the person makes, kept between videos.
enum SubtitlePreferences {
    static var mode: SubtitleMode {
        get { SubtitleMode(rawValue: UserDefaults.standard.string(forKey: "subtitleMode") ?? "") ?? .bilingual }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "subtitleMode") }
    }

    static var size: SubtitleSize {
        get { SubtitleSize(rawValue: UserDefaults.standard.string(forKey: "subtitleSize") ?? "") ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "subtitleSize") }
    }

    static func label(_ mode: SubtitleMode) -> String {
        switch mode {
        case .bilingual: return "双语"
        case .original: return "仅原文"
        case .translation: return "仅中文"
        case .off: return "关闭"
        }
    }
}

/// One video playing: the AVPlayer, its clock, the subtitle line on screen,
/// Picture in Picture, the lock screen controls and the saved position.
/// The screen that shows it can close while Picture in Picture keeps it alive.
@MainActor
@Observable
final class PlayerController: NSObject {
    let item: RemoteItem
    let file: RemoteFile
    let subtitles: RemoteSubtitles?
    @ObservationIgnored let player: AVPlayer

    private(set) var isPlaying = false
    private(set) var isBuffering = true
    private(set) var hasStarted = false
    private(set) var currentTime: Double = 0
    private(set) var duration: Double
    private(set) var failure: String?
    private(set) var cueIndex: Int?
    private(set) var isPictureInPictureActive = false
    private(set) var isPictureInPicturePossible = false
    /// While dragging the scrubber: the time under the finger.
    var scrubTime: Double?
    /// The picture's own size, for laying subtitles over it.
    private(set) var presentationSize: CGSize = .zero

    var rate: Float = 1 {
        didSet {
            player.defaultRate = rate
            if isPlaying { player.rate = rate }
            updateNowPlaying()
        }
    }

    var subtitleMode: SubtitleMode {
        didSet { SubtitlePreferences.mode = subtitleMode }
    }

    var subtitleSize: SubtitleSize {
        didSet { SubtitlePreferences.size = subtitleSize }
    }

    var availableModes: [SubtitleMode] { SubtitleMode.available(for: subtitles) }

    var currentLines: [SubtitleLine] {
        guard let subtitles, let cueIndex else { return [] }
        return subtitleMode.lines(for: subtitles.cues[cueIndex])
    }

    @ObservationIgnored private let positions: PositionStore
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var pip: AVPictureInPictureController?
    @ObservationIgnored private var lastSaved = Date.distantPast
    @ObservationIgnored private var commandTargets: [Any] = []
    @ObservationIgnored private var artwork: UIImage?
    @ObservationIgnored private var ended = false
    /// Called when Picture in Picture asks to bring the full player back.
    @ObservationIgnored var restoreInterface: (() -> Void)?

    init(item: RemoteItem, file: RemoteFile, url: URL, subtitles: RemoteSubtitles?, positions: PositionStore, artwork: UIImage?) {
        self.item = item
        self.file = file
        self.subtitles = subtitles
        self.positions = positions
        self.artwork = artwork
        duration = item.duration ?? 0
        subtitleMode = SubtitlePreferences.mode.resolved(for: subtitles)
        subtitleSize = SubtitlePreferences.size
        let playerItem = AVPlayerItem(asset: AVURLAsset(url: url))
        // Enough to ride out a short stall without buffering minutes of 4K
        // over a slow link before the first frame.
        playerItem.preferredForwardBufferDuration = 10
        player = AVPlayer(playerItem: playerItem)
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = true
        super.init()
        observe(playerItem)
    }

    // MARK: Transport

    func play() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        if duration > 0, currentTime >= duration - 1 { seek(to: 0) }
        player.playImmediately(atRate: rate)
    }

    func pause() {
        player.pause()
        savePosition()
    }

    func togglePlay() { isPlaying ? pause() : play() }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, duration > 0 ? duration - 0.5 : seconds))
        currentTime = clamped
        updateCue(clamped)
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateNowPlaying() }
        }
    }

    func skip(by seconds: Double) { seek(to: currentTime + seconds) }

    /// Starts at the saved position, or the given time.
    func start(at seconds: Double?) {
        if let seconds, seconds > 0 { seek(to: seconds) }
        installRemoteCommands()
        play()
    }

    /// Stops for good: saves the position and lets go of the system hooks.
    func end() {
        guard !ended else { return }
        ended = true
        savePosition()
        player.pause()
        pip?.stopPictureInPicture()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        observations = []
        let center = MPRemoteCommandCenter.shared()
        for target in commandTargets {
            center.playCommand.removeTarget(target)
            center.pauseCommand.removeTarget(target)
            center.togglePlayPauseCommand.removeTarget(target)
            center.skipForwardCommand.removeTarget(target)
            center.skipBackwardCommand.removeTarget(target)
            center.changePlaybackPositionCommand.removeTarget(target)
        }
        commandTargets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        player.replaceCurrentItem(with: nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Picture in Picture

    func attach(_ layer: AVPlayerLayer) {
        guard pip == nil || pip?.playerLayer !== layer, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let controller = AVPictureInPictureController(playerLayer: layer)
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
        controller?.delegate = self
        pip = controller
        if let controller {
            observations.append(controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
                let possible = c.isPictureInPicturePossible
                MainActor.assumeIsolated { self?.isPictureInPicturePossible = possible }
            })
        }
    }

    func togglePictureInPicture() {
        guard let pip else { return }
        pip.isPictureInPictureActive ? pip.stopPictureInPicture() : pip.startPictureInPicture()
    }

    // MARK: Observation

    private func observe(_ playerItem: AVPlayerItem) {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        observations.append(player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPlaying = status != .paused
                self.isBuffering = status == .waitingToPlayAtSpecifiedRate
                if status == .playing { self.hasStarted = true }
                self.updateNowPlaying()
            }
        })
        observations.append(playerItem.observe(\.status, options: [.new]) { [weak self] item, _ in
            let failed = item.status == .failed
            let seconds = item.duration.seconds
            MainActor.assumeIsolated {
                guard let self else { return }
                if failed { self.failure = "这个视频现在放不了，请稍后再试" }
                if seconds.isFinite, seconds > 0 { self.duration = seconds }
                self.updateNowPlaying()
            }
        })
        observations.append(playerItem.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            MainActor.assumeIsolated {
                if size.width > 0, size.height > 0 { self?.presentationSize = size }
            }
        })
        NotificationCenter.default.addObserver(self, selector: #selector(didPlayToEnd), name: AVPlayerItem.didPlayToEndTimeNotification, object: playerItem)
    }

    @objc private nonisolated func didPlayToEnd() {
        MainActor.assumeIsolated {
            savePosition()
            isPlaying = false
        }
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite, scrubTime == nil else { return }
        currentTime = seconds
        updateCue(seconds)
        if isPlaying, Date().timeIntervalSince(lastSaved) > 5 { savePosition() }
    }

    private func updateCue(_ seconds: Double) {
        let index = subtitles?.index(at: seconds)
        if index != cueIndex { cueIndex = index }
    }

    private func savePosition() {
        lastSaved = Date()
        guard duration > 0, currentTime > 0 else { return }
        positions.record(itemID: item.id, seconds: currentTime, duration: duration)
    }

    // MARK: Lock screen

    private func installRemoteCommands() {
        guard commandTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        commandTargets = [
            center.playCommand.addTarget { [weak self] _ in self?.play(); return .success },
            center.pauseCommand.addTarget { [weak self] _ in self?.pause(); return .success },
            center.togglePlayPauseCommand.addTarget { [weak self] _ in self?.togglePlay(); return .success },
            center.skipForwardCommand.addTarget { [weak self] _ in self?.skip(by: 10); return .success },
            center.skipBackwardCommand.addTarget { [weak self] _ in self?.skip(by: -10); return .success },
            center.changePlaybackPositionCommand.addTarget { [weak self] event in
                guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
                self?.seek(to: event.positionTime)
                return .success
            },
        ]
    }

    private func updateNowPlaying() {
        guard !ended else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(player.rate) : 0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let site = item.site { info[MPMediaItemPropertyArtist] = site }
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

extension PlayerController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { isPictureInPictureActive = true }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            isPictureInPictureActive = false
            // Closed from the small window with the full player gone: done.
            if PlayerPresenter.shared.controller !== self { end() }
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            PlayerPresenter.shared.restore(self)
            completionHandler(true)
        }
    }
}
