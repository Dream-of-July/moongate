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

    /// The transcript under the upright picture: on until turned off.
    static var showsTranscript: Bool {
        get { UserDefaults.standard.object(forKey: "showsTranscript") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showsTranscript") }
    }
}

/// A subtitle line ready to draw, with the language its glyphs follow, so
/// Japanese kanji do not come out in Chinese forms.
struct ShownLine: Hashable {
    var role: SubtitleLine.Role
    var text: String
    var language: Locale.Language?
}

/// AVFoundation calls back on threads it picks; the controller's state
/// lives on the main actor.
private func onMain(_ body: @escaping @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated(body)
    } else {
        DispatchQueue.main.async { MainActor.assumeIsolated(body) }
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
    /// Nil until they arrive when they were not cached (see `loadSubtitles`).
    private(set) var subtitles: RemoteSubtitles?
    private(set) var isLoadingSubtitles = false
    /// The video has subtitles but they did not arrive: said where the
    /// transcript goes, with 重试, rather than left out without a word.
    private(set) var subtitlesFailed = false
    /// How the subtitles were fetched, for 重试.
    @ObservationIgnored private var subtitleLoad: (@MainActor () async -> RemoteSubtitles?)?
    @ObservationIgnored let player: AVPlayer

    private(set) var isPlaying = false
    /// Waiting for data for more than a moment; the short wait at every
    /// start does not count, so nothing flickers.
    private(set) var isBuffering = false
    /// From opening, or from a rebuild, until the picture can show at the
    /// start point.
    private(set) var isPreparing = true
    private(set) var currentTime: Double = 0
    private(set) var duration: Double
    /// One plain sentence; set only after a quiet rebuild has failed too.
    private(set) var failure: String?
    /// The cue on the picture now; nil between cues.
    private(set) var cueIndex: Int?
    /// The last cue that has begun: the rolling list keeps it lit through
    /// the pause before the next one.
    private(set) var transcriptIndex: Int?
    private(set) var isPictureInPictureActive = false
    private(set) var isPictureInPicturePossible = false
    /// While dragging the scrubber: the time under the finger.
    var scrubTime: Double?
    /// The picture's own size, for laying subtitles over it.
    private(set) var presentationSize: CGSize = .zero
    /// The person wants it playing, even while it loads or recovers.
    private(set) var wantsPlay = false

    var rate: Float = 1 {
        didSet {
            player.defaultRate = rate
            if isPlaying { player.rate = rate }
            updateNowPlaying()
        }
    }

    /// What is shown now. Setting it is the person's choice, remembered for
    /// the next video; the mode resolved for this video's subtitles is not.
    var subtitleMode: SubtitleMode {
        get { shownMode }
        set {
            shownMode = newValue
            SubtitlePreferences.mode = newValue
        }
    }

    private var shownMode: SubtitleMode

    var subtitleSize: SubtitleSize {
        didSet { SubtitlePreferences.size = subtitleSize }
    }

    /// The person's choice, remembered for the next video. Upright, the
    /// transcript then shows under the picture and the picture itself
    /// carries no line, so the same words never show twice.
    var showsTranscript: Bool {
        didSet { SubtitlePreferences.showsTranscript = showsTranscript }
    }

    /// 双语, the original, the translation, 关闭; just 关闭 when there are none.
    var availableModes: [SubtitleMode] { SubtitleMode.available(for: subtitles) }

    /// Subtitles with lines in them: something to choose and to read along.
    var hasSubtitles: Bool { availableModes.count > 1 }

    /// The transcript is on screen when upright: chosen, and there is one.
    var isTranscriptShown: Bool { showsTranscript && hasSubtitles }

    /// The play button shows pause while a start or a rebuild is on its way.
    var intendsToPlay: Bool { isPlaying || (isPreparing && wantsPlay) }

    /// Worth a spinner: loading, and not failed or playing in the small window.
    var isLoading: Bool { (isPreparing || isBuffering) && failure == nil && !isPictureInPictureActive }

    /// "双语", "原文", "中文", "关闭", in the Mac's words.
    func modeName(_ mode: SubtitleMode) -> String {
        RemoteWording.modeName(mode, original: originalLanguage, translation: translationLanguage)
    }

    /// The lines over the picture now, laid out as the Mac does: the
    /// translation above, the original under it.
    var currentLines: [ShownLine] {
        guard let subtitles, let cueIndex, subtitles.cues.indices.contains(cueIndex) else { return [] }
        let cue = subtitles.cues[cueIndex]
        return shownMode.lines(for: cue).map { tag($0, in: cue) }
    }

    /// One cue in the transcript, in the picture's order (translation above
    /// the original), as the Mac's transcript lists it. With subtitles off
    /// it still lists everything there is, as the Mac's does.
    func transcriptLines(at index: Int) -> [ShownLine] {
        guard let subtitles, subtitles.cues.indices.contains(index) else { return [] }
        let cue = subtitles.cues[index]
        let mode = shownMode == .off ? SubtitleMode.bilingual.resolved(for: subtitles) : shownMode
        return mode.lines(for: cue).map { tag($0, in: cue) }
    }

    private var originalLanguage: String? { subtitles?.originalLanguage ?? item.subtitleTracks.first?.originalLanguage }
    private var translationLanguage: String? { subtitles?.targetLanguage ?? item.subtitleTracks.first?.targetLanguage }

    private func tag(_ line: SubtitleLine, in cue: RemoteCue) -> ShownLine {
        let code = line.text == cue.original ? originalLanguage : translationLanguage
        return ShownLine(role: line.role, text: line.text, language: code.map { Locale.Language(identifier: $0) })
    }

    /// A working address again after the bridge restarted; set by the
    /// launcher, used when the item is rebuilt.
    @ObservationIgnored var freshURL: (() async -> URL)?

    @ObservationIgnored private let positions: PositionStore
    @ObservationIgnored private var url: URL
    @ObservationIgnored private var artwork: UIImage?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var playerObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private var itemObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private var itemTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var appTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var pip: AVPictureInPictureController?
    @ObservationIgnored private var pipObservation: NSKeyValueObservation?
    /// A layer from a newly shown screen, waiting for the small window to close.
    @ObservationIgnored private var pendingLayer: AVPlayerLayer?
    @ObservationIgnored private var commandTargets: [Any] = []
    @ObservationIgnored private var subtitleTask: Task<Void, Never>?
    @ObservationIgnored private var bufferingTask: Task<Void, Never>?
    @ObservationIgnored private var lastSaved = Date.distantPast
    @ObservationIgnored private var ended = false
    /// Played to the end: the position is no longer worth keeping.
    @ObservationIgnored private var finished = false
    /// Where to land once the item is ready; `exact` for a tap on a line.
    @ObservationIgnored private var pendingStart: (time: Double, exact: Bool)?
    @ObservationIgnored private var lastGoodTime: Double = 0
    @ObservationIgnored private var quietRetries = 0
    @ObservationIgnored private var isRecovering = false
    @ObservationIgnored private var recoveredAt: Double?

    init(item: RemoteItem, file: RemoteFile, url: URL, subtitles: RemoteSubtitles?, positions: PositionStore, artwork: UIImage?) {
        self.item = item
        self.file = file
        self.url = url
        self.subtitles = subtitles
        self.positions = positions
        self.artwork = artwork
        duration = item.duration ?? 0
        shownMode = SubtitlePreferences.mode.resolved(for: subtitles)
        subtitleSize = SubtitlePreferences.size
        showsTranscript = SubtitlePreferences.showsTranscript
        player = AVPlayer()
        // No AirPlay: the subtitles are drawn over the picture by the app and
        // would not reach a TV.
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = true
        super.init()
        observePlayer()
        load(Self.makeItem(url))
        // Also covers a video going on in Picture in Picture after its screen closed.
        appTokens = [
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                onMain { self?.savePosition() }
            },
        ]
    }

    // MARK: Subtitles

    /// Fetches the subtitles while the video already plays, and switches them
    /// on as they arrive.
    func loadSubtitles(_ load: @escaping @MainActor () async -> RemoteSubtitles?) {
        subtitleTask?.cancel()
        subtitleLoad = load
        isLoadingSubtitles = true
        subtitlesFailed = false
        subtitleTask = Task { [weak self] in
            let loaded = await load()
            guard let self, !Task.isCancelled, !self.ended else { return }
            self.isLoadingSubtitles = false
            guard let loaded else {
                self.subtitlesFailed = true
                return
            }
            self.subtitles = loaded
            self.shownMode = SubtitlePreferences.mode.resolved(for: loaded)
            self.updateCue(self.currentTime)
        }
    }

    // MARK: Transport

    func play() {
        if failure != nil { return retry() }
        wantsPlay = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        if duration > 0, currentTime >= duration - 1 {
            finished = false
            seek(to: 0)
        }
        // A resume seek is on its way; playing now would flash the start.
        guard pendingStart == nil else { return }
        player.playImmediately(atRate: rate)
    }

    func pause() {
        wantsPlay = false
        player.pause()
        savePosition()
    }

    func togglePlay() { intendsToPlay ? pause() : play() }

    /// Exact: a tap on a line, a skip, the scrubber or the lock screen.
    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, duration > 0 ? duration - 0.5 : seconds))
        currentTime = clamped
        updateCue(clamped)
        // Picked by the item alone, not `isPreparing`: during the resume
        // seek the item is ready and nothing would read a stored start
        // again. A rebuild waiting to happen does need it stored.
        if isRecovering || player.currentItem?.status != .readyToPlay {
            // Not ready yet: land there first, rather than play from 0 and jump.
            pendingStart = (clamped, true)
            if player.rate != 0 { player.pause() }
            return
        }
        pendingStart = nil
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            onMain { self?.updateNowPlaying() }
        }
    }

    func skip(by seconds: Double) { seek(to: currentTime + seconds) }

    /// Starts at the saved position, or the given time.
    func start(at seconds: Double?) {
        installRemoteCommands()
        if let seconds, seconds > 0 {
            pendingStart = (seconds, false)
            currentTime = seconds
            updateCue(seconds)
            wantsPlay = true
            if player.currentItem?.status == .readyToPlay { becameReady() }
        } else {
            play()
        }
    }

    /// The transcript's 重试 after the subtitles did not arrive.
    func retrySubtitles() {
        guard subtitles == nil, let subtitleLoad else { return }
        loadSubtitles(subtitleLoad)
    }

    /// The 重试 button: one more go from where it stopped. If that fails
    /// too, the card comes back at once.
    func retry() {
        guard failure != nil else { return }
        failure = nil
        wantsPlay = true
        quietRetries = 1
        recover(after: 0)
    }

    /// Stops for good: saves the position and lets go of the system hooks.
    func end() {
        guard !ended else { return }
        savePosition()
        ended = true
        subtitleTask?.cancel()
        bufferingTask?.cancel()
        player.pause()
        pip?.stopPictureInPicture()
        pipObservation = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        playerObservations = []
        itemObservations = []
        for token in itemTokens + appTokens { NotificationCenter.default.removeObserver(token) }
        itemTokens = []
        appTokens = []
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

    /// Off for 1.0, as on the Mac: the subtitles are drawn over the picture
    /// by the app, and the system's small window shows only the video, so it
    /// would play without them (七月: 能做就做完，做不了先关掉;
    /// docs/exec-plans/2026-12-15-pip-subtitles.md). Without a controller
    /// there is no menu item and no automatic small window on leaving.
    static let offersPictureInPicture = false

    /// One Picture in Picture controller for the whole video; a screen shown
    /// again after a rotation or a restore hands it its new layer.
    func attach(_ layer: AVPlayerLayer) {
        guard Self.offersPictureInPicture, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if let pip {
            guard pip.contentSource?.playerLayer !== layer else { return }
            // Swapping the source while the small window is up would cut it off.
            if pip.isPictureInPictureActive {
                pendingLayer = layer
            } else {
                pip.contentSource = .init(playerLayer: layer)
            }
            return
        }
        let controller = AVPictureInPictureController(contentSource: .init(playerLayer: layer))
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        pip = controller
        pipObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            let possible = c.isPictureInPicturePossible
            onMain { self?.isPictureInPicturePossible = possible }
        }
    }

    func togglePictureInPicture() {
        guard let pip else { return }
        pip.isPictureInPictureActive ? pip.stopPictureInPicture() : pip.startPictureInPicture()
    }

    // MARK: Items

    private static func makeItem(_ url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        // Enough to ride out a short stall without buffering minutes of 4K
        // over a slow link before the first frame.
        item.preferredForwardBufferDuration = 10
        return item
    }

    private func load(_ playerItem: AVPlayerItem) {
        itemObservations = []
        for token in itemTokens { NotificationCenter.default.removeObserver(token) }
        itemObservations = [
            playerItem.observe(\.status, options: [.new]) { [weak self] item, _ in
                let status = item.status
                let seconds = item.duration.seconds
                onMain { self?.statusChanged(status, duration: seconds) }
            },
            playerItem.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
                let size = item.presentationSize
                onMain {
                    if size.width > 0, size.height > 0, self?.presentationSize != size { self?.presentationSize = size }
                }
            },
        ]
        let center = NotificationCenter.default
        itemTokens = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: playerItem, queue: .main) { [weak self] _ in
                onMain { self?.reachedEnd() }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: playerItem, queue: .main) { [weak self] _ in
                onMain { self?.itemFailed() }
            },
        ]
        player.replaceCurrentItem(with: playerItem)
    }

    private func statusChanged(_ status: AVPlayerItem.Status, duration seconds: Double) {
        guard !ended else { return }
        if seconds.isFinite, seconds > 0 { duration = seconds }
        switch status {
        case .readyToPlay: becameReady()
        case .failed: itemFailed()
        default: break
        }
        updateNowPlaying()
    }

    private func becameReady() {
        guard let start = pendingStart else {
            isPreparing = false
            if wantsPlay, player.timeControlStatus == .paused { player.playImmediately(atRate: rate) }
            return
        }
        pendingStart = nil
        // A resume lands on a nearby keyframe: a quick start beats frame
        // accuracy. A tap on a line asked for that exact line.
        let before = start.exact ? CMTime.zero : CMTime(seconds: 2, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: start.time, preferredTimescale: 600), toleranceBefore: before, toleranceAfter: .zero) { [weak self] _ in
            onMain {
                guard let self, !self.ended else { return }
                // A start stored meanwhile still has to happen.
                if self.pendingStart != nil { return self.becameReady() }
                self.isPreparing = false
                if self.wantsPlay { self.player.playImmediately(atRate: self.rate) }
                self.updateNowPlaying()
            }
        }
    }

    /// A dropped connection fails the item for good (AVPlayerItem cannot be
    /// reused), so build a new one at the last good time, once, quietly.
    private func itemFailed() {
        guard !ended, failure == nil, !isRecovering else { return }
        if quietRetries < 1 {
            quietRetries += 1
            recover(after: 1.5)
        } else {
            isPreparing = false
            failure = "视频没有加载出来"
        }
    }

    private func recover(after delay: Double) {
        isRecovering = true
        isPreparing = true
        let resumeAt = lastGoodTime
        Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self, !self.ended else { return }
            if let freshURL = self.freshURL { self.url = await freshURL() }
            guard !self.ended else { return }
            self.isRecovering = false
            // A seek made while waiting wins over where it broke.
            if let asked = self.pendingStart {
                self.recoveredAt = asked.time
            } else {
                self.recoveredAt = resumeAt
                self.pendingStart = resumeAt > 0 ? (resumeAt, false) : nil
                if resumeAt > 0 { self.currentTime = resumeAt }
            }
            self.load(Self.makeItem(self.url))
        }
    }

    private func reachedEnd() {
        guard !ended else { return }
        wantsPlay = false
        finished = true
        positions.markWatched(item.id)
        updateNowPlaying()
        PlayerPresenter.shared.finished(self)
    }

    // MARK: Observation

    private func observePlayer() {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = time.seconds
            onMain { self?.tick(seconds) }
        }
        playerObservations = [
            player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
                let status = player.timeControlStatus
                onMain {
                    guard let self, !self.ended else { return }
                    let wasPlaying = self.isPlaying
                    self.isPlaying = status != .paused
                    self.bufferingChanged(waiting: status == .waitingToPlayAtSpecifiedRate)
                    // Paused from anywhere (the PiP window, headphones, a call): keep the place.
                    if wasPlaying, status == .paused { self.savePosition() }
                    self.updateNowPlaying()
                }
            },
        ]
    }

    private func bufferingChanged(waiting: Bool) {
        guard waiting else {
            bufferingTask?.cancel()
            bufferingTask = nil
            if isBuffering { isBuffering = false }
            return
        }
        guard !isBuffering, bufferingTask == nil else { return }
        bufferingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.bufferingTask = nil
            if self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate { self.isBuffering = true }
        }
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite, scrubTime == nil, pendingStart == nil, !isPreparing else { return }
        currentTime = seconds
        updateCue(seconds)
        if player.currentItem?.status == .readyToPlay { lastGoodTime = seconds }
        // Playing well again after a rebuild: a later drop gets its own quiet retry.
        if let recoveredAt, seconds > recoveredAt + 10 {
            quietRetries = 0
            self.recoveredAt = nil
        }
        if isPlaying, Date().timeIntervalSince(lastSaved) > 5 { savePosition() }
    }

    private func updateCue(_ seconds: Double) {
        let index = subtitles?.index(at: seconds)
        if index != cueIndex { cueIndex = index }
        let started = subtitles.flatMap { Self.lastStarted($0.cues, at: seconds) }
        if started != transcriptIndex { transcriptIndex = started }
    }

    private static func lastStarted(_ cues: [RemoteCue], at time: Double) -> Int? {
        var lo = 0, hi = cues.count - 1
        var found: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= time { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found
    }

    private func savePosition() {
        lastSaved = Date()
        guard !finished, duration > 0, currentTime > 0 else { return }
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
        onMain { [weak self] in self?.isPictureInPictureActive = true }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        onMain { [weak self] in
            guard let self else { return }
            self.isPictureInPictureActive = false
            if let layer = self.pendingLayer {
                self.pendingLayer = nil
                self.pip?.contentSource = .init(playerLayer: layer)
            }
            // Closed from the small window with the full player gone: done.
            if PlayerPresenter.shared.controller !== self {
                self.end()
                PlayerPresenter.shared.ended(self)
            }
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        onMain { [weak self] in
            if let self { PlayerPresenter.shared.restore(self) }
            completionHandler(true)
        }
    }
}
