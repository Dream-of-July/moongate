import AppKit
import AVFoundation
import Combine
import Foundation
import MoongateCore
import MoongateStream
import Observation

/// Playback commands for the web view the page already owns.
@MainActor
protocol WebsitePlayback: AnyObject {
    func play()
    func pause()
    func seek(_ value: Double)
    func speed(_ value: Float)
}

extension StreamSession: WebsitePlayback {}

/// One open video: its player, its subtitle and where playback is in it.
/// Owned by the player window's page; the picture, the soft subtitle, the
/// subtitle menu and the transcript all read from here. It plays on while
/// the main window is hidden: the player is a window of its own, and closing
/// it is what stops playback.
@MainActor
@Observable
final class PlaybackSession {
    enum SubtitleState: Equatable {
        case loading
        case loaded
        /// No subtitle file could be read for this version.
        case none
    }

    private weak var website: (any WebsitePlayback)?
    @ObservationIgnored private var websiteRequestID: UUID?
    @ObservationIgnored private var websiteSeekSentAt: Date?
    private(set) var player: AVPlayer?
    private(set) var url: URL?
    private(set) var document: SubtitleDocument?
    private(set) var subtitleState: SubtitleState = .loading
    private(set) var transcriptFileReads = TranscriptFileReads()
    private(set) var availability = SubtitleDisplayMode.Availability.none
    private(set) var currentCueIndex: Int?
    private(set) var mode: SubtitleDisplayMode = .off
    /// The played picture already carries subtitles.
    private(set) var videoHasBurnedSubtitles = false
    /// The picture's size once AVFoundation knows it.
    private(set) var videoSize: CGSize?
    private(set) var previewFrames: PlayerPreviewFrames?
    /// The open file could not be played after all (AVPlayerItem failed). The page
    /// says so instead of staying black.
    private(set) var failedToOpen = false
    /// Playing, or waiting to play: the Controls menu says Pause.
    private(set) var isPlaying = false
    /// The rate playback goes at, as the system's speed menu sets it too.
    private(set) var speed: Float = 1
    /// Soft subtitles shown for a moment after going back with them off, so
    /// a line missed can be read (TV3b). nil the rest of the time.
    private(set) var peekMode: SubtitleDisplayMode?
    /// The last seconds of the video, or its end: the Up Next card shows.
    private(set) var isNearEnd = false
    /// The open file's picture is drawn by the app, not the system (AV1, TV4).
    private(set) var decodesInSoftware = false

    /// The subtitle drawn over the picture: the chosen mode, or the one
    /// shown for a moment after going back.
    var shownMode: SubtitleDisplayMode { mode == .off ? peekMode ?? .off : mode }

    /// The subtitle switch only acts on a picture that is on screen and a
    /// subtitle that was read. Without a picture (missing, undecodable or
    /// still being checked) the switch and its menu commands are disabled.
    var canSwitchMode: Bool { canControlPlayback && subtitleState == .loaded }

    var currentCue: SubtitleDocument.Cue? {
        guard let document, let currentCueIndex, document.cues.indices.contains(currentCueIndex) else { return nil }
        return document.cues[currentCueIndex]
    }

    // MARK: Screen text and glosses

    /// Screen text belongs to the file source, not to a replacement online clock.
    private var fileScreenText: ScreenTextDocument?
    private var showsFileScreenText = true
    var screenText: ScreenTextDocument? { showsFileScreenText ? fileScreenText : nil }
    /// The translations of on-screen text to draw now. Changes only when a
    /// label comes or goes, or when the labels were planned again.
    private(set) var activeScreenLabels: [ScreenTextTimeline.Entry] = []
    /// The video has translations of on-screen text that found a place.
    private(set) var hasScreenText = false
    /// The video has term glosses that may be shown and fit somewhere.
    private(set) var hasGlosses = false
    /// The two layers' switches, remembered for the next video. They are
    /// independent of the subtitle mode and of each other.
    private(set) var showsScreenText: Bool
    private(set) var showsGlosses: Bool
    /// The items as the last plan left them, in the document's order: which
    /// found a place and which did not (`noRoom`, `capExceeded`, `tooShort`). Empty
    /// until the labels were planned.
    private(set) var plannedScreenItems: [ScreenTextDocument.Item] = []
    /// Each cue's translation with its gloss, for the whole video.
    private var glossTexts: [SubtitleDocument.CueKey: String] = [:]

    /// On-screen translations need a picture; they do not need subtitles.
    var canToggleScreenText: Bool { player != nil && hasScreenText }
    var canToggleGlosses: Bool { canSwitchMode && hasGlosses }

    /// The current cue's translation with a term's explanation in it, when
    /// this cue carries one and glosses are shown in this mode.
    var currentGlossedTranslation: String? {
        guard showsGlosses, shownMode.showsGlosses, !glossTexts.isEmpty,
              let document, let currentCueIndex, let key = document.key(at: currentCueIndex) else { return nil }
        return glossTexts[key]
    }

    /// Where every label is, planned once per document and layout.
    @ObservationIgnored private(set) var screenTimeline = ScreenTextTimeline.empty
    /// `activeScreenLabels` as positions in the timeline, for the per-tick check.
    @ObservationIgnored private var activeScreenIndices: [Int] = []
    @ObservationIgnored private var appearance = SubtitleOverlayAppearance()
    /// The layout the labels and glosses were last planned for.
    @ObservationIgnored private var plannedLayout: SubtitleLayout?
    /// The subtitles the labels were last planned around.
    @ObservationIgnored private var plannedSubtitles: [ScreenTextPlacement.Subtitle] = []
    /// How often the labels and the glosses were planned (tests).
    @ObservationIgnored private(set) var screenPlanCount = 0
    @ObservationIgnored private(set) var glossPlanCount = 0
    /// Placing the labels of a long document runs off the main thread.
    @ObservationIgnored private var screenPlanTask: Task<Void, Never>?
    @ObservationIgnored private var screenPlanGeneration = 0
    /// More items than this are placed off the main thread: placing compares
    /// every label with every text on screen beside it.
    static let backgroundPlanThreshold = 200
    /// Places the labels; tests pass their own to see where it runs.
    @ObservationIgnored var screenPlanner: @Sendable (
        [ScreenTextDocument.Item], SubtitleLayout, [ScreenTextPlacement.Subtitle]
    ) -> ScreenTextPlacement.Plan = {
        ScreenTextPlacement.plan(items: $0, layout: $1, subtitles: $2)
    }

    /// The person's edits of the screen text on their way to the file.
    @ObservationIgnored private var screenTextSaveTask: Task<Void, Never>?
    @ObservationIgnored private var screenTextNeedsSave = false
    @ObservationIgnored private var screenTextSaver: ScreenTextSaver?
    /// What the file holds while edits are being saved: shown again when a
    /// save fails.
    @ObservationIgnored private var savedScreenText: ScreenTextDocument?
    /// The file `screenText` was read from: an edit is only written back to
    /// that file. Nil for a document that was not read from the library.
    @ObservationIgnored private(set) var screenTextOrigin: ScreenTextOrigin?
    @ObservationIgnored private var savedScreenTextOrigin: ScreenTextOrigin?

    /// Set when the person picked a mode for this video; until then a newly
    /// loaded subtitle may still change the starting mode.
    @ObservationIgnored private var modeWasChosen = false
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private weak var observedPlayer: AVPlayer?
    @ObservationIgnored private var presentationObservation: NSKeyValueObservation?
    @ObservationIgnored private var subtitleKey: String?
    @ObservationIgnored private var subtitleReadIntent: TranscriptFileReads.Intent?
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    /// An exact binding, not just a URL: loading the same URL again still
    /// creates another stream and cannot revive the previous callbacks.
    struct CaptionLifetime: Equatable {
        fileprivate let id = UUID()
        fileprivate let streamURL: URL?
    }

    @ObservationIgnored private(set) var captionLifetime = CaptionLifetime(streamURL: nil)
    /// Called when the picture's size becomes known, so the overlay can lay out.
    @ObservationIgnored var onVideoSizeChange: (() -> Void)?
    @ObservationIgnored private var peekGeneration = 0

    // MARK: Software picture (TV4)

    /// The state of the open file on disk when it was opened. A different
    /// state of the same file (a conversion replaced it) opens anew.
    @ObservationIgnored private(set) var openIdentity: PlaybackFileIdentity?
    /// Draws the picture of a file the system cannot decode. Made once the
    /// file passed the speed check and the item can play; stopped whenever the
    /// picture leaves the screen, since its decode thread holds hundreds of MB.
    @ObservationIgnored private(set) var softwareRenderer: SoftwareVideoRenderer?
    /// The track, once the speed check passed.
    @ObservationIgnored private var softwareInfo: VideoTrackInfo?
    /// The speed check runs: playback that is asked for waits for it.
    @ObservationIgnored private(set) var isCheckingSoftwarePlayback = false
    /// The picture could not be drawn here: nothing plays until the file goes.
    @ObservationIgnored private var softwarePlaybackGaveUp = false
    @ObservationIgnored private var softwareGeneration = 0
    @ObservationIgnored private var viewIsAttached = false
    /// A seek while playing holds the player at rate 0 until the new picture is
    /// up, so the sound does not run ahead of a frozen picture. The target.
    @ObservationIgnored private(set) var heldSeekTarget: Double?
    /// The picture the renderer last said is up after a restart (the start,
    /// a seek): where it starts and ends. Not kept current while it plays.
    @ObservationIgnored private(set) var shownPicture: (start: Double, end: Double)?
    @ObservationIgnored private var heldSeekGeneration = 0
    @ObservationIgnored private var softwareActivityReported = false
    @ObservationIgnored private var keepsDisplayAwake = false
    @ObservationIgnored private var displaySleepActivity: NSObjectProtocol?
    /// Called when the renderer appears or goes, so the view shows it.
    @ObservationIgnored var onSoftwareRendererChange: (() -> Void)?
    /// The app cannot draw this file here after all (too slow, or the decoder
    /// gave up): the page goes back to the conversion path.
    @ObservationIgnored var onSoftwarePlaybackFailed: ((PlaybackFileIdentity) -> Void)?
    /// True while the app draws a video and it plays; background conversions
    /// are lowered meanwhile.
    @ObservationIgnored var onSoftwarePlaybackActivity: ((Bool) -> Void)?
    /// Seam: the speed check, from the position playback starts at. nil when
    /// this Mac cannot draw the file in real time.
    @ObservationIgnored var softwarePlaybackCheck: (AVAsset, Double) async -> VideoTrackInfo? = { asset, seconds in
        await PlaybackSession.checkSoftwarePlayback(asset, at: seconds)
    }
    /// Seam: makes the renderer for the open item.
    @ObservationIgnored var makeSoftwareRenderer: (AVPlayerItem, VideoTrackInfo) -> SoftwareVideoRenderer = { item, info in
        SoftwareVideoRenderer(asset: item.asset, item: item, info: info)
    }

    /// How long a held seek waits for the new picture before playing on anyway.
    static let heldSeekTimeout: Double = 2.5
    /// How close to the seek's target the first new picture lies, beyond
    /// the time it is shown for.
    static let heldSeekTolerance: Double = 0.25

    /// How long subtitles stay after going back with them off.
    static let peekSeconds: Double = 10
    /// How long before the end the Up Next card shows.
    static let nearEndSeconds: Double = 10
    /// A time this close before where playback ended is still the end.
    static let endTolerance: Double = 0.05

    // MARK: Position

    /// Said on the picture when the video picked up where it was left.
    struct ResumeNotice: Equatable, Identifiable {
        let id = UUID()
        let seconds: Double
    }

    /// Set after the video went back to where it was left, until it is
    /// dismissed, played from the beginning or moved by hand.
    private(set) var resumeNotice: ResumeNotice?

    /// Where the new player goes once its item can play.
    private struct PendingStart {
        enum Origin {
            /// The position remembered for this video.
            case stored(PlaybackPosition)
            /// The same video was showing in another file.
            case carried
            case subtitleMatch
        }

        let seconds: Double
        let origin: Origin
    }

    @ObservationIgnored private var positions: PlaybackPositionStore?
    @ObservationIgnored private(set) var positionItemID: UUID?
    @ObservationIgnored private var pendingStart: PendingStart?
    @ObservationIgnored private var pendingSubtitleStart: (seconds: Double, isCurrent: () -> Bool)?
    /// The place carried from a file that closed while the next one is not
    /// playable yet (a new file is checked first): the next file goes on
    /// from there.
    @ObservationIgnored private var carriedOverGap: PendingStart?
    /// When the last file closed with none to follow yet; nil while one is open.
    @ObservationIgnored private var gapStartedAt: Date?
    /// A file that was playing goes on playing in the next one only when that
    /// one comes within this many seconds (it was being checked). Later (the
    /// file was missing or could not play here for a while) it opens paused.
    static let playsOnAcrossGap: TimeInterval = 10
    /// Playback was asked for while the start was being set; it begins after.
    /// Observed: the Controls menu already says Pause then.
    private var playsAfterStart = false
    /// Only the current player's current startup seek can complete the resume.
    @ObservationIgnored private var startGeneration = 0
    @ObservationIgnored private var isSeekingStart = false
    @ObservationIgnored private var itemIsReady = false
    /// The open file's length, once AVFoundation knows it.
    private(set) var duration: Double?
    @ObservationIgnored private var lastTime: Double = 0
    /// Where playback reached the end, until it moves back from there.
    private var endedAt: Double?

    /// Keep the entire last line readable. Checking the track instead of the
    /// current cue avoids flashing the card in the gaps between lines.
    var canOfferUpNext: Bool {
        guard isNearEnd else { return false }
        if endedAt != nil { return true }
        return !videoHasBurnedSubtitles && (shownMode == .off || document?.cues.isEmpty != false)
    }
    @ObservationIgnored private var lastPeriodicSave: Date?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var pauseObservation: NSKeyValueObservation?
    @ObservationIgnored private var speedObservation: NSKeyValueObservation?
    @ObservationIgnored private var endObserver: AnyCancellable?
    @ObservationIgnored private var terminateObserver: AnyCancellable?
    /// While a video plays its position is saved this often, so quitting
    /// abruptly loses at most this much.
    static let periodicSaveInterval: TimeInterval = 5
    /// A move of the time by more than this is a seek, not playback.
    static let jumpThreshold: Double = 1.5

    /// Seams for the tests: a player without a file never becomes ready,
    /// never moves and never finishes seeking.
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored var playerTime: (AVPlayer) -> Double = { $0.currentTime().seconds }
    @ObservationIgnored var startSeeker: (AVPlayer, Double, @escaping @MainActor (Bool) -> Void) -> Void = { player, seconds, done in
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { finished in
            Task { @MainActor in done(finished) }
        }
    }

    static let modeKey = "player.subtitleMode"
    static let screenTextKey = ScreenTextPreferences.showsScreenTextKey
    static let glossesKey = ScreenTextPreferences.showsGlossesKey
    static let observerInterval = CMTime(value: 1, timescale: 30)

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.object(forKey: "player.volume") as? Double ?? 1
        volume = saved.isFinite ? min(1, max(0, saved)) : 1
        isMuted = defaults.bool(forKey: "player.muted")
        // Both layers are on until the person turns them off.
        showsScreenText = defaults.object(forKey: Self.screenTextKey) as? Bool ?? true
        showsGlosses = defaults.object(forKey: Self.glossesKey) as? Bool ?? true
    }

    // MARK: Transport

    let clock = PlayerClock()
    private(set) var volume: Double
    private(set) var isMuted: Bool
    @ObservationIgnored private var clockVisible = false
    @ObservationIgnored private var lastClockUpdate = -TimeInterval.infinity

    func setVolume(_ value: Double) {
        guard value.isFinite else { return }
        let next = min(1, max(0, value))
        if isMuted && (next > volume || value > 1) { setMuted(false) }
        volume = next
        player?.volume = Float(next)
        defaults.set(next, forKey: "player.volume")
    }

    /// No sound, muted or turned all the way down.
    var isSilent: Bool { isMuted || volume <= 0 }

    /// Unmute is always heard: from a volume of zero it goes to half.
    func toggleMute() {
        let silent = isSilent
        setMuted(!silent)
        if silent, volume <= 0 { setVolume(0.5) }
    }

    private func setMuted(_ muted: Bool) {
        isMuted = muted
        player?.isMuted = muted
        defaults.set(muted, forKey: "player.muted")
    }

    // MARK: Audio tracks

    /// The file's own audio tracks, when there is a choice.
    private(set) var audioTracks: [AVMediaSelectionOption] = []
    private(set) var audioTrack: AVMediaSelectionOption?
    @ObservationIgnored private var audioGroup: AVMediaSelectionGroup?

    private func loadAudioTracks(of player: AVPlayer) {
        audioTracks = []
        audioTrack = nil
        audioGroup = nil
        guard let item = player.currentItem else { return }
        Task { [weak self, weak player] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible), group.options.count > 1,
                  let self, let player, self.player === player else { return }
            audioGroup = group
            audioTracks = group.options
            audioTrack = item.currentMediaSelection.selectedMediaOption(in: group)
        }
    }

    func selectAudioTrack(_ track: AVMediaSelectionOption) {
        guard let audioGroup, audioTracks.contains(track) else { return }
        player?.currentItem?.select(track, in: audioGroup)
        audioTrack = track
    }

    func showClock(_ visible: Bool) {
        clockVisible = visible
        if visible, scrubState == nil { clock.seconds = currentTime }
    }

    private func tickClock(_ seconds: Double) {
        guard clockVisible, scrubState == nil, seconds.isFinite else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastClockUpdate >= 0.095 || !isPlaying || abs(clock.seconds - seconds) > 1 else { return }
        lastClockUpdate = now
        clock.seconds = seconds
    }

    private struct ScrubTarget {
        let seconds: Double
        let exact: Bool
    }

    private final class ScrubState {
        var pending: ScrubTarget?
        var seeking = false
        var ending = false
    }

    @ObservationIgnored private var scrubState: ScrubState? {
        didSet { if scrubState == nil, resumesAfterScrub { resumesAfterScrub = false } }
    }
    /// Playback goes on once the scrub lands: the button still says Pause.
    private var resumesAfterScrub = false
    @ObservationIgnored var scrubSeeker: (AVPlayer, Double, CMTime, @escaping @MainActor (Bool) -> Void) -> Void = {
        player, seconds, tolerance, done in
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { finished in
            Task { @MainActor in done(finished) }
        }
    }

    func scrub(_ seconds: Double) { queueScrub(seconds, exact: false) }
    func endScrub(_ seconds: Double) { queueScrub(seconds, exact: true) }

    func finishInterruptedScrub() {
        if scrubState?.ending == false { endScrub(clock.seconds) }
    }

    private func queueScrub(_ seconds: Double, exact: Bool) {
        guard let player, let duration, seconds.isFinite, website == nil else { return }
        let target = min(duration, max(0, seconds))
        if scrubState == nil {
            let resumes = togglePauses
            scrubState = ScrubState()
            resumesAfterScrub = resumes
            playsAfterStart = false
            releaseHeldSeek(playing: false)
            player.pause()
        }
        guard let state = scrubState else { return }
        clock.seconds = target
        prepareUserSeek(target)
        state.ending = exact
        state.pending = ScrubTarget(seconds: target, exact: exact)
        runScrub(state, player: player)
    }

    private func runScrub(_ state: ScrubState, player: AVPlayer) {
        guard !state.seeking, let target = state.pending else { return }
        state.pending = nil
        state.seeking = true
        let tolerance = target.exact ? CMTime.zero : CMTime(seconds: 0.5, preferredTimescale: 600)
        scrubSeeker(player, target.seconds, tolerance) { [weak self, weak player] finished in
            guard let self, let player, self.player === player, self.scrubState === state else { return }
            state.seeking = false
            if state.pending != nil { return self.runScrub(state, player: player) }
            guard target.exact else { return }
            let resumes = self.resumesAfterScrub
            self.scrubState = nil
            if !finished { self.clock.seconds = self.currentTime }
            if resumes {
                self.playsAfterStart = true
                self.beginPlaybackIfAsked(at: finished ? target.seconds : nil)
            }
        }
    }

    // MARK: Video

    /// Opens `url` in a new player when it differs from the open one, or is
    /// another state of the same file (`identity`). `nil` closes the player
    /// (the video cannot play here). `decodesInSoftware`: the app draws the
    /// picture (TV4); a new player goes on where the old one was, at its speed.
    func setVideo(
        _ url: URL?,
        hasBurnedSubtitles: Bool,
        decodesInSoftware: Bool = false,
        identity: PlaybackFileIdentity? = nil
    ) {
        if videoHasBurnedSubtitles != hasBurnedSubtitles {
            videoHasBurnedSubtitles = hasBurnedSubtitles
            if !modeWasChosen { applyInitialMode() }
        }
        let reopens = url != nil && (
            decodesInSoftware != self.decodesInSoftware || (identity != nil && identity != openIdentity)
        )
        guard url != self.url || reopens else { return }
        // Another file of the same video goes on where this one was, also
        // when there was a moment without a playable file in between.
        scrubState = nil
        clock.seconds = 0
        let carried = carriedStart() ?? carriedOverGap
        savePosition(commits: true)
        removeTimeObserver()
        presentationObservation = nil
        removePositionObservers()
        player?.pause()
        resetSoftwarePicture()
        self.url = url
        isPlaying = false
        self.decodesInSoftware = url != nil && decodesInSoftware
        openIdentity = url == nil ? nil : identity
        videoSize = nil
        failedToOpen = false
        duration = nil
        isNearEnd = false
        endedAt = nil
        itemIsReady = false
        invalidateStartSeek()
        resumeNotice = nil
        guard let url else {
            player = nil
            previewFrames = nil
            audioTracks = []
            audioTrack = nil
            audioGroup = nil
            pendingStart = nil
            // Kept with `playsAfterStart` for the file that comes next.
            carriedOverGap = carried
            gapStartedAt = now()
            return
        }
        // Back after a long while without a file: it opens where it was, paused.
        if let gapStartedAt, now().timeIntervalSince(gapStartedAt) > Self.playsOnAcrossGap {
            playsAfterStart = false
        }
        gapStartedAt = nil
        let player = AVPlayer(url: url)
        // Another file of the same video keeps the speed it was watched at.
        player.volume = Float(volume)
        player.isMuted = isMuted
        player.defaultRate = speed
        self.player = player
        loadAudioTracks(of: player)
        // Not for a picture the system cannot decode, nor over the network.
        previewFrames = decodesInSoftware || !url.isFileURL ? nil : PlayerPreviewFrames(url: url)
        pendingStart = carried ?? storedStart()
        carriedOverGap = nil
        if pendingStart == nil { playsAfterStart = false }
        lastTime = 0
        observePosition(of: player)
        // No system picture means no AirPlay video either (TV4).
        player.allowsExternalPlayback = !decodesInSoftware
        if decodesInSoftware {
            // presentationSize stays 0×0 for a track the system cannot decode;
            // the size comes from the track once it is checked.
            checkSoftwarePlayback(of: player)
        } else {
            presentationObservation = player.currentItem?.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor [weak self, weak item] in
                    guard let self, let item, let size = PresentationSizeSample.read(
                        from: item, current: self.player?.currentItem, { item.presentationSize }
                    ) else { return }
                    self.updateVideoSize(size)
                }
            }
        }
        addTimeObserver()
    }

    func updateVideoSize(_ size: CGSize) {
        let next: CGSize? = size.width > 0 && size.height > 0 ? size : nil
        guard next != videoSize else { return }
        videoSize = next
        // Labels are placed for the picture's proportions.
        planLayers()
        onVideoSizeChange?()
    }

    /// The picture is on screen: follow playback, and draw it when the app does.
    func attachView() {
        viewIsAttached = true
        addTimeObserver()
        startSoftwarePictureIfReady()
        if decodesInSoftware, pendingStart == nil { beginPlaybackIfAsked() }
    }

    /// The picture left the screen: stop and stop following.
    func detachView() {
        viewIsAttached = false
        scrubState = nil
        clockVisible = false
        savePosition(commits: true)
        player?.pause()
        removeTimeObserver()
        stopSoftwarePicture()
    }

    /// The page is gone. Coming back reads the subtitle again if this read
    /// was cut short, and the next picture view follows playback again.
    func close() {
        // Any unfinished read, including a reload while an older document is
        // still shown, is forgotten so the next appearance starts it again.
        if captionLifetime.streamURL != nil {
            useFileCaptions()
        } else {
            captionLifetime = CaptionLifetime(streamURL: nil)
            cancelSubtitleRead()
        }
        invalidateStartSeek()
        pendingSubtitleStart = nil
        attachWebsite(nil)
        detachView()
        // The page is gone: coming back starts from the remembered place,
        // paused, rather than playing on by surprise.
        carriedOverGap = nil
        gapStartedAt = nil
        playsAfterStart = false
        endPeek()
    }

    private func addTimeObserver() {
        guard let player, timeObserver == nil else { return }
        observedPlayer = player
        timeObserver = player.addPeriodicTimeObserver(forInterval: Self.observerInterval, queue: .main) { [weak self, weak player] _ in
            // Delivered on the main queue, as requested above.
            MainActor.assumeIsolated {
                guard let self, let player, self.player === player else { return }
                self.updateTime(self.playerTime(player))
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

    // MARK: Position

    /// Remembers where this video is left, under its library item. Called
    /// once, before the first `setVideo`.
    func trackPositions(of itemID: UUID, in store: PlaybackPositionStore) {
        guard positionItemID == nil else { return }
        positionItemID = itemID
        positions = store
        // Quitting does not take the page away first.
        terminateObserver = NotificationCenter.default
            .publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.savePosition(commits: true) }
            }
    }

    /// The person asked to play: after the start position is set, when it
    /// is still being set.
    func startPlayback(fromBeginning: Bool = false) {
        if fromBeginning { return restartFromBeginning() }
        if let website {
            if itemIsReady { website.play() } else { playsAfterStart = true }
            return
        }
        guard let player else { return }
        if pendingStart != nil {
            playsAfterStart = true
            // An interrupted seek is retried only by another Play request.
            if itemIsReady { seekToPendingStart() }
        } else if decodesInSoftware {
            // A live picture hold already owns this play request.
            guard heldSeekTarget == nil else { return }
            playsAfterStart = true
            beginPlaybackIfAsked()
        } else {
            player.play()
        }
    }

    /// Wait for the actual file to be ready before claiming the search result.
    func startPlaybackAtSubtitleMatch(_ seconds: Double, ifCurrent: @escaping () -> Bool) {
        pendingSubtitleStart = (seconds, ifCurrent)
        if itemIsReady, prepareSubtitleStart() { seekToPendingStart() }
    }

    @discardableResult
    private func prepareSubtitleStart() -> Bool {
        guard let request = pendingSubtitleStart else { return false }
        pendingSubtitleStart = nil
        guard request.isCurrent(), request.seconds.isFinite, request.seconds >= 0,
              duration.map({ request.seconds < $0 }) ?? true else { return false }
        invalidateStartSeek()
        resumeNotice = nil
        pendingStart = PendingStart(seconds: request.seconds, origin: .subtitleMatch)
        releaseHeldSeek(playing: false)
        player?.pause()
        playsAfterStart = true
        return true
    }

    /// Forgets where the video was left and plays it from the start.
    func restartFromBeginning() {
        if let positions, let positionItemID { positions.remove(positionItemID) }
        playsAfterStart = false
        seek(to: 0)
        if website != nil { return startPlayback() }
        // A picture the app draws: Play waits for its speed check, and for
        // the picture at the start (a seek held for it plays on by itself).
        playsAfterStart = true
        beginPlaybackIfAsked(at: 0)
    }

    /// Hides the notice; with an id, only if that notice is still shown.
    func dismissResumeNotice(_ id: ResumeNotice.ID? = nil) {
        guard id == nil || resumeNotice?.id == id else { return }
        resumeNotice = nil
    }

    private func startTarget(for pending: PendingStart, duration: Double?) -> Double? {
        var target: Double?
        switch pending.origin {
        case .stored(let position):
            switch PlaybackResumePolicy.resume(position, duration: duration) {
            case .resume(let seconds): target = seconds
            case .discard: if let positions, let positionItemID { positions.remove(positionItemID) }
            case .keep: if let positions, let positionItemID { positions.markLengthUnknown(positionItemID) }
            }
        case .carried, .subtitleMatch:
            target = duration.map { min(pending.seconds, $0) } ?? pending.seconds
        }
        return target
    }

    /// The open item can play and its length is known (nil: unknown). The
    /// player goes to its start position before anything is heard.
    func itemBecameReady(duration: Double?) {
        itemIsReady = true
        self.duration = duration
        prepareSubtitleStart()
        startSoftwarePictureIfReady()
        seekToPendingStart()
    }

    private func seekToPendingStart() {
        guard !isSeekingStart, !failedToOpen else { return }
        // Nothing to go to: a play that waited for the picture's check may begin.
        guard let pending = pendingStart, let player else { return beginPlaybackIfAsked() }
        guard let target = startTarget(for: pending, duration: duration) else {
            pendingStart = nil
            return beginPlaybackIfAsked()
        }
        startGeneration += 1
        let generation = startGeneration
        isSeekingStart = true
        startSeeker(player, target) { [weak self, weak player] finished in
            guard let self, let player, self.player === player,
                  self.isSeekingStart, generation == self.startGeneration else { return }
            self.isSeekingStart = false
            guard finished else {
                // Keep the pending position so pause/close cannot replace it with zero.
                // Neither the resume notice nor queued autoplay has been earned.
                self.playsAfterStart = false
                if case .subtitleMatch = pending.origin { self.pendingStart = nil }
                return
            }
            self.updateTime(target)
            self.pendingStart = nil
            if case .stored = pending.origin { self.resumeNotice = ResumeNotice(seconds: target) }
            self.beginPlaybackIfAsked(at: target)
        }
    }

    private func invalidateStartSeek() {
        startGeneration += 1
        isSeekingStart = false
    }

    /// `start`: where playback starts, when a seek there may still be under way.
    private func beginPlaybackIfAsked(at start: Double? = nil) {
        guard playsAfterStart, !holdsPlaybackForPicture, let player, heldSeekTarget == nil else { return }
        if decodesInSoftware, !viewIsAttached || !itemIsReady { return }
        playsAfterStart = false
        // A picture the app draws is decoded from the keyframe before the
        // start: the sound waits for evidence that a picture was queued.
        let start = start ?? currentTime
        if decodesInSoftware,
           !(shownPicture.map { Self.pictureShows(start, from: $0.start, to: $0.end) } ?? false) {
            holdForPicture(at: start, player: player)
        } else {
            player.play()
        }
    }

    /// Where the same video should go on in another file, taken from the
    /// player that is about to close.
    private func carriedStart() -> PendingStart? {
        guard let player else { return nil }
        if let pendingStart {
            if case .subtitleMatch = pendingStart.origin { return nil }
            return pendingStart
        }
        let seconds = playerTime(player)
        guard seconds.isFinite, seconds > 0.5 else { return nil }
        // A seek held for the picture is playback too.
        playsAfterStart = player.rate > 0 || heldSeekTarget != nil
        return PendingStart(seconds: seconds, origin: .carried)
    }

    private func storedStart() -> PendingStart? {
        guard let positions, let positionItemID, let position = positions.position(for: positionItemID) else {
            return nil
        }
        return PendingStart(seconds: position.seconds, origin: .stored(position))
    }

    /// Saves where the video is, unless its start is still being set: the
    /// remembered position must not be overwritten by the 0 it opens at.
    /// `commits`: the covers show the change.
    func savePosition(commits: Bool) {
        guard let positions, let positionItemID, pendingStart == nil, itemIsReady else { return }
        if let player {
            positions.record(playerTime(player), duration: duration, for: positionItemID, commits: commits)
        } else if website != nil, let duration {
            positions.record(lastTime, duration: duration, for: positionItemID, commits: commits)
        } else { return }
        lastPeriodicSave = now()
    }

    /// Called for every time the player reports: a seek by hand dismisses
    /// the notice, and playback is saved every few seconds.
    private func followPosition(_ seconds: Double) {
        let jumped = abs(seconds - lastTime) > Self.jumpThreshold
        lastTime = seconds
        if jumped, resumeNotice != nil, pendingStart == nil { resumeNotice = nil }
        guard positions != nil, let player, player.rate > 0 else { return }
        if let last = lastPeriodicSave, now().timeIntervalSince(last) < Self.periodicSaveInterval { return }
        savePosition(commits: false)
    }

    /// Pausing, by the person or because the window was hidden, saves.
    func playbackPaused() {
        savePosition(commits: true)
    }

    /// Watched to the end: next time it starts at the beginning.
    func playbackReachedEnd() {
        resumeNotice = nil
        endedAt = player.map(playerTime).flatMap { $0.isFinite ? $0 : nil } ?? duration
        if !isNearEnd { isNearEnd = true }
        if let positions, let positionItemID { positions.remove(positionItemID) }
    }

    private func observePosition(of player: AVPlayer) {
        // Also without a store: another file of the same video waits for it.
        guard let item = player.currentItem else { return }
        let itemID = ObjectIdentifier(item)
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            if item.status == .failed {
                Task { @MainActor [weak self] in
                    guard let self, self.player?.currentItem.map(ObjectIdentifier.init) == itemID else { return }
                    self.itemFailedToOpen()
                }
                return
            }
            guard item.status == .readyToPlay else { return }
            let seconds = item.duration.seconds
            let duration: Double? = seconds.isFinite && seconds > 0 ? seconds : nil
            Task { @MainActor [weak self] in
                guard let self, !self.itemIsReady,
                      self.player?.currentItem.map(ObjectIdentifier.init) == itemID else { return }
                self.itemBecameReady(duration: duration)
            }
        }
        pauseObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let paused = player.timeControlStatus == .paused
            let playerID = ObjectIdentifier(player)
            Task { @MainActor [weak self] in
                guard let self, self.player.map(ObjectIdentifier.init) == playerID else { return }
                // A seek held for the picture is not a pause, nor is a pause
                // that was already over when this arrived.
                if paused, self.heldSeekTarget != nil || (self.decodesInSoftware && player.timeControlStatus != .paused) {
                    return
                }
                if self.isPlaying == paused { self.isPlaying = !paused }
                if paused { self.playbackPaused() }
                self.updateSoftwareActivity()
            }
        }
        // The speed menu of the system's playback bar sets the default rate.
        speedObservation = player.observe(\.defaultRate, options: [.new]) { [weak self] player, _ in
            let rate = player.defaultRate
            let playerID = ObjectIdentifier(player)
            Task { @MainActor [weak self] in
                guard let self, self.player.map(ObjectIdentifier.init) == playerID, self.speed != rate else { return }
                self.speed = rate
            }
        }
        endObserver = NotificationCenter.default
            .publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.player?.currentItem.map(ObjectIdentifier.init) == itemID else { return }
                    self.playbackReachedEnd()
                }
            }
    }

    /// The player could not open the file. What it says why stays in the log.
    func itemFailedToOpen() {
        guard !failedToOpen else { return }
        failedToOpen = true
        invalidateStartSeek()
        // No path or query in the log.
        let reason = LinkFailureClassifier.sanitizedReason(player?.currentItem?.error?.localizedDescription ?? "")
        DiagnosticLog.shared.error("player could not open the video: \(reason)", category: "player")
    }

    private func removePositionObservers() {
        statusObservation = nil
        pauseObservation = nil
        speedObservation = nil
        endObserver = nil
    }

    // MARK: Time

    /// Moves the current cue; it changes only when another cue starts or ends.
    func updateTime(_ seconds: Double) {
        tickClock(seconds)
        let next = document?.cueIndex(at: seconds)
        if next != currentCueIndex { currentCueIndex = next }
        updateScreenLabels(at: seconds)
        followPosition(seconds)
        // The player reports its time once more as it stops at the end, also
        // for a clip too short for the last-seconds window: the card stays
        // until playback moves back from there.
        let stillAtEnd = endedAt.map { seconds.isFinite && seconds >= $0 - Self.endTolerance } ?? false
        if endedAt != nil, !stillAtEnd { endedAt = nil }
        let nearEnd = stillAtEnd || Self.isNearEnd(seconds, duration: duration)
        if nearEnd != isNearEnd { isNearEnd = nearEnd }
    }

    /// In the last `nearEndSeconds` of a video whose length is known.
    static func isNearEnd(_ seconds: Double, duration: Double?) -> Bool {
        guard let duration, duration > nearEndSeconds, seconds.isFinite else { return false }
        return seconds >= duration - nearEndSeconds
    }

    /// Publishes the labels on screen only when one came or went.
    private func updateScreenLabels(at seconds: Double) {
        guard !screenTimeline.isActiveSet(activeScreenIndices, at: seconds) else { return }
        activeScreenIndices = screenTimeline.activeIndices(at: seconds)
        activeScreenLabels = screenTimeline.entries(activeScreenIndices)
    }

    private var currentTime: Double {
        if website != nil { return lastTime }
        let time = player.map(playerTime) ?? 0
        return time.isFinite ? time : 0
    }

    /// Jumps exactly to `seconds`, not to the nearest key frame.
    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let target = max(0, seconds)
        if website != nil {
            resumeNotice = nil
            pendingStart = PendingStart(seconds: target, origin: .carried)
            websiteSeekSentAt = nil
            applyWebsiteStart()
            return
        }
        let resumes = resumesAfterScrub
        scrubState = nil
        prepareUserSeek(target)
        // Another seek while one is held moves the hold to the new place.
        if let player, heldSeekTarget != nil || (softwareRenderer != nil && player.rate != 0) {
            holdForPicture(at: target, player: player)
        }
        player?.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        // The scrub it replaces had paused playback.
        if resumes {
            playsAfterStart = true
            beginPlaybackIfAsked(at: target)
        }
    }

    private func prepareUserSeek(_ target: Double) {
        // A place the person picked wins over the one playback would start at.
        if pendingStart != nil {
            pendingStart = nil
            invalidateStartSeek()
            beginPlaybackIfAsked()
        }
        // Between two files: the next one starts at the picked place.
        if carriedOverGap != nil {
            carriedOverGap = PendingStart(seconds: target, origin: .carried)
        }
        resumeNotice = nil
        updateTime(target)
    }

    func seek(toCue index: Int) {
        guard let document, document.cues.indices.contains(index) else { return }
        seek(to: document.cues[index].start)
        // A cue that starts where the previous one ends must win the boundary.
        if currentCueIndex != index, document.cues[index].end > document.cues[index].start {
            currentCueIndex = index
        }
    }

    // MARK: Controls

    /// The Controls menu, the space bar and the media keys work on a picture
    /// that is on screen.
    var canControlPlayback: Bool { player != nil || website != nil }

    func attachWebsite(_ next: (any WebsitePlayback)?) {
        guard website !== next else { return }
        if website != nil { savePosition(commits: true) }
        invalidateStartSeek()
        website = next
        websiteRequestID = nil
        websiteSeekSentAt = nil
        pendingStart = next == nil ? nil : storedStart()
        lastPeriodicSave = nil
        lastTime = 0
        duration = nil
        itemIsReady = false
        isPlaying = false
        playsAfterStart = false
        resumeNotice = nil
    }

    /// A new play request for the same page must not reload the website.
    @discardableResult
    func playWebsite(_ request: LibraryWorkspaceModel.PlaybackRequest) -> Bool {
        guard website != nil, request.itemID == positionItemID, request.requestID != websiteRequestID else { return false }
        websiteRequestID = request.requestID
        if let seconds = request.startSeconds, seconds.isFinite {
            seek(to: seconds)
        } else if request.fromBeginning {
            restartFromBeginning()
            return true
        }
        startPlayback()
        return true
    }

    /// Wait for metadata before comparing lengths. A live stream with no
    /// known duration never seeks to, or overwrites, a saved VOD position.
    private func applyWebsiteStart() {
        guard let website, let duration, let pending = pendingStart, websiteSeekSentAt == nil else { return }
        guard let target = startTarget(for: pending, duration: duration) else {
            pendingStart = nil
            return
        }
        websiteSeekSentAt = now()
        website.seek(target)
    }

    func followWebsite(seconds: Double, total: Double, playing: Bool) {
        guard let website, seconds.isFinite, seconds >= 0 else { return }
        let paused = isPlaying && !playing
        let moved = lastTime != seconds
        if isPlaying != playing { isPlaying = playing }
        itemIsReady = true
        duration = total.isFinite && total > 0 ? total : nil
        applyWebsiteStart()
        if playsAfterStart {
            playsAfterStart = false
            if !playing { website.play() }
        }
        updateTime(seconds)
        // The sample that dispatched an asynchronous seek still reports
        // the old time. Never save that over the position we just read.
        if let pending = pendingStart {
            guard let duration, let sent = websiteSeekSentAt else { return }
            let arrived = abs(seconds - min(pending.seconds, duration)) <= Self.jumpThreshold
            guard arrived || (seconds > 0 && now().timeIntervalSince(sent) >= Self.periodicSaveInterval) else { return }
            pendingStart = nil
            websiteSeekSentAt = nil
            if arrived, case .stored = pending.origin { resumeNotice = ResumeNotice(seconds: pending.seconds) }
        }
        if paused || (!playing && moved) {
            savePosition(commits: true)
        } else if playing, lastPeriodicSave.map({ now().timeIntervalSince($0) >= Self.periodicSaveInterval }) ?? true {
            savePosition(commits: false)
        }
    }

    /// Previous and Next Line need lines to go to.
    var canStepLines: Bool { canControlPlayback && document?.cues.isEmpty == false }

    /// Where the skips and the line steps go from: the place playback is
    /// about to start at while the player is still getting there, so a skip
    /// in the first moment does not throw the resume point away for 0:10.
    private var controlTime: Double {
        pendingStart?.seconds ?? currentTime
    }

    /// What Play/Pause will do next: Pause while playing, and also while a
    /// play that was asked for waits for the start place.
    var togglePauses: Bool { isPlaying || playsAfterStart || heldSeekTarget != nil || resumesAfterScrub || (player?.rate ?? 0) != 0 }

    /// Play or Pause, as the space bar and the media keys do.
    func togglePlayback() {
        if let website {
            if isPlaying { website.pause() } else { website.play() }
            return
        }
        if togglePauses {
            pause()
        } else if let duration, pendingStart == nil, currentTime >= duration - 0.5 {
            // Watched to the end: Play starts it again.
            restartFromBeginning()
        } else {
            startPlayback()
        }
    }

    func pause() {
        resumesAfterScrub = false
        website?.pause()
        playsAfterStart = false
        releaseHeldSeek(playing: false)
        player?.pause()
    }

    /// Back or forward by `seconds`, never past either end.
    func skip(by seconds: Double) {
        guard canControlPlayback else { return }
        var target = controlTime + seconds
        if let duration { target = min(target, duration) }
        seek(to: target)
        if seconds < 0 { peekAfterGoingBack() }
    }

    /// The previous or the next line of the subtitle. Previous goes to the
    /// start of the line being heard first, as a CD player's Back does, so a
    /// line can be heard again.
    func stepLine(forward: Bool) {
        guard let document,
              let index = LineStep.target(starts: document.cues.map(\.start), at: controlTime, forward: forward)
        else { return }
        seek(toCue: index)
        if !forward { peekAfterGoingBack() }
    }

    /// Going back with subtitles off shows them for `peekSeconds`: the person
    /// went back because a line was missed. Only our own Back commands do
    /// this; the system bar's buttons cannot be told apart from a seek.
    private func peekAfterGoingBack() {
        guard mode == .off, !videoHasBurnedSubtitles, subtitleState == .loaded else { return }
        let shown = availability.preferred
        guard shown != .off else { return }
        peekMode = shown
        peekGeneration += 1
        let generation = peekGeneration
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.peekSeconds))
            guard let self, generation == self.peekGeneration else { return }
            self.endPeek()
        }
    }

    /// The subtitles shown after going back go away.
    func endPeek() {
        peekGeneration += 1
        if peekMode != nil { peekMode = nil }
    }

    /// The speed playback goes at, kept when playback pauses and goes on.
    func setSpeed(_ rate: Float) {
        if let website, rate > 0 { speed = rate; website.speed(rate); return }
        guard let player, rate > 0 else { return }
        speed = rate
        player.defaultRate = rate
        if player.rate != 0 { player.rate = rate }
    }

    // MARK: Subtitle

    func useStreamCaptions(at url: URL) -> CaptionLifetime {
        replaceCaptionLifetime(CaptionLifetime(streamURL: url))
        return captionLifetime
    }

    func useFileCaptions() {
        guard captionLifetime.streamURL != nil else { return }
        replaceCaptionLifetime(CaptionLifetime(streamURL: nil))
    }

    func ownsStreamCaptions(_ lifetime: CaptionLifetime) -> Bool {
        lifetime.streamURL != nil && lifetime == captionLifetime
    }

    func ownsFileCaptions(_ lifetime: CaptionLifetime) -> Bool {
        lifetime.streamURL == nil && lifetime == captionLifetime
    }

    func publishStreamCaptions(_ document: SubtitleDocument?, from lifetime: CaptionLifetime) {
        guard ownsStreamCaptions(lifetime) else { return }
        applyDocument(document)
        planLayers(glosses: true)
    }

    func followStreamWebsite(from lifetime: CaptionLifetime, seconds: Double, total: Double, playing: Bool) {
        guard ownsStreamCaptions(lifetime) else { return }
        followWebsite(seconds: seconds, total: total, playing: playing)
    }

    private func replaceCaptionLifetime(_ lifetime: CaptionLifetime) {
        captionLifetime = lifetime
        cancelSubtitleRead()
        subtitleKey = nil
        showsFileScreenText = false
        endPeek()
        applyDocument(nil)
        planLayers(screen: true, glosses: true)
    }

    private func cancelSubtitleRead() {
        if loadTask != nil || transcriptFileReads.presentedEdition != nil { subtitleKey = nil }
        loadTask?.cancel()
        loadTask = nil
        subtitleReadIntent = nil
        transcriptFileReads = TranscriptFileReads()
    }

    /// Reads the subtitle, and the screen text beside it, off the main thread
    /// when `key` (the version, its subtitle files and its screen text file)
    /// changed. Neither closure may touch the main actor.
    @discardableResult
    func loadSubtitle(
        key: String,
        screenTextOrigin origin: ScreenTextOrigin? = nil,
        screenText loadScreenText: @escaping @Sendable () -> ScreenTextDocument? = { nil },
        _ load: @escaping @Sendable () -> SubtitleDocument?
    ) -> Task<Void, Never>? {
        loadSubtitle(key: key, intent: nil, origin: origin, screenText: loadScreenText) { (load(), nil) }
    }

    @discardableResult
    func loadSubtitle(
        transcript intent: TranscriptFileReads.Intent,
        screenTextOrigin origin: ScreenTextOrigin? = nil,
        screenText loadScreenText: @escaping @Sendable () -> ScreenTextDocument? = { nil },
        _ load: @escaping @Sendable () -> LoadedSubtitleDocument?
    ) -> Task<Void, Never>? {
        loadSubtitle(key: intent.key, intent: intent, origin: origin, screenText: loadScreenText) {
            let resolved = load()
            return (resolved?.document, resolved)
        }
    }

    private func loadSubtitle(
        key: String, intent: TranscriptFileReads.Intent?, origin: ScreenTextOrigin?,
        screenText loadScreenText: @escaping @Sendable () -> ScreenTextDocument?,
        _ load: @escaping @Sendable () -> (SubtitleDocument?, LoadedSubtitleDocument?)
    ) -> Task<Void, Never>? {
        let lifetime = captionLifetime
        guard ownsFileCaptions(lifetime), key != subtitleKey || intent != subtitleReadIntent else { return nil }
        subtitleKey = key
        subtitleReadIntent = intent
        let read = transcriptFileReads.begin(intent)
        loadTask?.cancel()
        if document == nil { subtitleState = .loading }
        let returningFromStream = !showsFileScreenText
        let task = Task<Void, Never> { [weak self] in
            // Let old, already authorised file edits finish before admitting a
            // fresh file read; they are never shown on the online clock.
            if returningFromStream { await self?.settleScreenTextEdits() }
            guard !Task.isCancelled else { return }
            let loaded = await Task.detached(priority: .userInitiated) { (load(), loadScreenText()) }.value
            guard !Task.isCancelled, let self, self.ownsFileCaptions(lifetime),
                  self.subtitleKey == key, self.subtitleReadIntent == intent else { return }
            self.loadTask = nil
            // An edit on its way to the file is newer than what was read; the
            // read is what a failed save goes back to.
            let editing = self.hasPendingScreenTextEdits
            if editing {
                if let read = loaded.1 {
                    self.savedScreenText = read
                    self.savedScreenTextOrigin = origin
                }
            } else {
                self.fileScreenText = loaded.1
                self.screenTextOrigin = origin
            }
            self.showsFileScreenText = true
            self.applyDocument(loaded.0.0)
            self.transcriptFileReads.finish(read, loaded: loaded.0.1)
            self.planLayers(screen: !editing, glosses: true)
        }
        loadTask = task
        return task
    }

    /// A successful write may replace the underlying resolver receipt without
    /// changing the selected track, such as the first adopted correction sidecar.
    func acceptTranscriptCorrection(_ loaded: LoadedSubtitleDocument, after read: TranscriptFileReads.Read) {
        guard transcriptFileReads.adopt(loaded, after: read) else { return }
        setDocument(loaded.document)
    }

    /// The resolver no longer selects what was on screen. Retire the action
    /// immediately; the normal source path will reread, never reapply the edit.
    func recheckTranscriptRead(after read: TranscriptFileReads.Read) {
        guard transcriptFileReads.current(matching: read.intent)?.read == read else { return }
        subtitleKey = nil
        _ = transcriptFileReads.begin(read.intent)
    }

    func setDocument(_ document: SubtitleDocument?) {
        guard ownsFileCaptions(captionLifetime) else { return }
        applyDocument(document)
        // A corrected cue may gain or lose its gloss; the labels only move
        // when the subtitle lines they keep clear of changed.
        planLayers(glosses: true)
    }

    private func applyDocument(_ document: SubtitleDocument?) {
        self.document = document
        subtitleState = document == nil ? .none : .loaded
        availability = SubtitleDisplayMode.Availability(document)
        if modeWasChosen, availability.allows(mode) {
            // Keep what the person chose.
        } else {
            modeWasChosen = false
            applyInitialMode()
        }
        currentCueIndex = document?.cueIndex(at: currentTime)
    }

    /// The screen text of the open video; nil when it has none.
    func setScreenText(_ screenText: ScreenTextDocument?) {
        self.fileScreenText = screenText
        planLayers(screen: true, glosses: true)
    }

    /// The subtitle settings. Labels keep clear of the subtitle's side of the
    /// picture and glosses must fit the subtitle's size, so both are planned
    /// again when these change.
    func setAppearance(_ appearance: SubtitleOverlayAppearance) {
        guard appearance != self.appearance else { return }
        self.appearance = appearance
        planLayers()
    }

    /// Places the labels and assigns the glosses for the whole video, with the
    /// Core's own rules. Each runs when what it reads was read anew or the
    /// layout changed; never per frame.
    private func planLayers(screen: Bool = false, glosses: Bool = false) {
        let layout = appearance.layout(videoSize: videoSize)
        let layoutChanged = layout != plannedLayout
        plannedLayout = layout
        // Glosses first: labels keep clear of the subtitle lines with them.
        if glosses || layoutChanged { planGlosses(layout) }
        let subtitles = screenSubtitles()
        let subtitlesChanged = subtitles != plannedSubtitles
        plannedSubtitles = subtitles
        if screen || layoutChanged || subtitlesChanged { planScreenLabels(layout, subtitles: subtitles) }
    }

    /// Every cue in each way it can be shown (the person may switch the mode
    /// while the labels stay), glosses included.
    private func screenSubtitles() -> [ScreenTextPlacement.Subtitle] {
        guard let document, screenText?.items.isEmpty == false else { return [] }
        return document.cues.enumerated().flatMap { index, cue -> [ScreenTextPlacement.Subtitle] in
            let glossed = document.key(at: index).flatMap { glossTexts[$0] }
            return [SubtitleDisplayMode.original, .translation, .bilingual].compactMap { mode in
                var text = mode.text(for: cue)
                if let glossed, mode.showsGlosses, text.translation != nil { text.translation = glossed }
                guard text.translation != nil || text.original != nil else { return nil }
                return ScreenTextPlacement.Subtitle(
                    start: cue.start, end: cue.end,
                    text: .roles(translation: text.translation, original: text.original)
                )
            }
        }
    }

    private func planScreenLabels(_ layout: SubtitleLayout, subtitles: [ScreenTextPlacement.Subtitle]) {
        // Whatever was being placed is for an older document or layout.
        screenPlanGeneration += 1
        screenPlanTask?.cancel()
        screenPlanTask = nil
        guard let items = screenText?.items, !items.isEmpty else { return applyScreenPlan(nil) }
        screenPlanCount += 1
        guard items.count > Self.backgroundPlanThreshold else {
            return applyScreenPlan(screenPlanner(items, layout, subtitles))
        }
        // The labels drawn now stay until the new ones are placed.
        let generation = screenPlanGeneration
        screenPlanTask = Task { [weak self] in
            let planner = self?.screenPlanner
            let plan = await Task.detached(priority: .userInitiated) {
                planner?(items, layout, subtitles)
            }.value
            guard let self, generation == self.screenPlanGeneration else { return }
            self.screenPlanTask = nil
            self.applyScreenPlan(plan)
        }
    }

    /// Waits for labels being placed off the main thread (tests).
    func settleScreenPlan() async {
        while let task = screenPlanTask { await task.value }
    }

    private func applyScreenPlan(_ plan: ScreenTextPlacement.Plan?) {
        screenTimeline = plan.map { ScreenTextTimeline(labels: $0.labels) } ?? .empty
        let planned = plan?.items ?? []
        if planned != plannedScreenItems { plannedScreenItems = planned }
        if hasScreenText != !screenTimeline.isEmpty { hasScreenText = !screenTimeline.isEmpty }
        // The labels may be other ones at the same positions: publish anew.
        activeScreenIndices = screenTimeline.activeIndices(at: currentTime)
        let active = screenTimeline.entries(activeScreenIndices)
        if active != activeScreenLabels { activeScreenLabels = active }
    }

    private func planGlosses(_ layout: SubtitleLayout) {
        let glosses = PlayerGlosses.shown(screenText?.glosses ?? [])
        if glosses.isEmpty || document == nil {
            if !glossTexts.isEmpty { glossTexts = [:] }
        } else {
            glossPlanCount += 1
            glossTexts = PlayerGlosses.texts(document: document, glosses: glosses, layout: layout)
        }
        if hasGlosses != !glossTexts.isEmpty { hasGlosses = !glossTexts.isEmpty }
    }

    // MARK: Editing screen text

    /// Writes a document to its file; false when it could not be saved.
    typealias ScreenTextSaver = @MainActor (ScreenTextDocument) async -> Bool

    /// An edit is being saved or waits to be.
    var hasPendingScreenTextEdits: Bool { screenTextSaveTask != nil || screenTextNeedsSave }

    /// Applies the person's edit: the picture and the list show it at once,
    /// and `save` writes it in the background. Edits made while one is being
    /// saved go out together in the next save. When a save fails, the screen
    /// text goes back to what the file holds. False when the edit changes
    /// nothing.
    @discardableResult
    func editScreenText(_ edit: ScreenTextEdit, save: @escaping ScreenTextSaver) -> Bool {
        guard let current = screenText, let edited = edit.applied(to: current) else { return false }
        if !hasPendingScreenTextEdits {
            savedScreenText = current
            savedScreenTextOrigin = screenTextOrigin
        }
        setScreenText(edited)
        screenTextSaver = save
        screenTextNeedsSave = true
        saveScreenTextIfNeeded()
        return true
    }

    private func saveScreenTextIfNeeded() {
        guard screenTextSaveTask == nil, screenTextNeedsSave,
              let document = fileScreenText, let save = screenTextSaver else { return }
        screenTextNeedsSave = false
        screenTextSaveTask = Task { [weak self] in
            let saved = await save(document)
            guard let self else { return }
            self.screenTextSaveTask = nil
            if saved {
                self.savedScreenText = document
                self.saveScreenTextIfNeeded()
            } else {
                // Edits made meanwhile were built on the one that failed.
                self.screenTextNeedsSave = false
                self.screenTextOrigin = self.savedScreenTextOrigin
                self.setScreenText(self.savedScreenText)
            }
            if !self.hasPendingScreenTextEdits {
                self.savedScreenText = nil
                self.savedScreenTextOrigin = nil
                self.screenTextSaver = nil
            }
        }
    }

    /// Waits until every edit was saved or given up (tests).
    func settleScreenTextEdits() async {
        while let task = screenTextSaveTask { await task.value }
    }

    func setShowsScreenText(_ shows: Bool) {
        guard hasScreenText, shows != showsScreenText else { return }
        showsScreenText = shows
        defaults.set(shows, forKey: Self.screenTextKey)
    }

    func setShowsGlosses(_ shows: Bool) {
        guard hasGlosses, shows != showsGlosses else { return }
        showsGlosses = shows
        defaults.set(shows, forKey: Self.glossesKey)
    }

    /// The person's choice; remembered for the next video.
    func select(_ mode: SubtitleDisplayMode) {
        guard availability.allows(mode) else { return }
        modeWasChosen = true
        self.mode = mode
        endPeek()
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

/// Where Previous Line and Next Line go from a moment of the video.
enum LineStep {
    /// Previous Line goes to the line before once the one being heard is
    /// younger than this; otherwise to that line's own start.
    static let restartThreshold: Double = 1
    /// A line that starts this close after the moment is not "next": the
    /// player is already there.
    static let nextTolerance: Double = 0.05

    /// The index of the line to go to; nil when there is none that way.
    static func target(starts: [Double], at time: Double, forward: Bool) -> Int? {
        if forward {
            return starts.indices
                .filter { starts[$0] > time + nextTolerance }
                .min { starts[$0] < starts[$1] }
        }
        return starts.indices
            .filter { starts[$0] < time - restartThreshold }
            .max { starts[$0] < starts[$1] }
            ?? (starts.indices.min { starts[$0] < starts[$1] }.flatMap { time > starts[$0] ? $0 : nil })
    }
}

// MARK: - Software picture (TV4)

/// AV1 software playback. The player keeps the sound, the clock, the controls,
/// resume and the subtitles; `SoftwareVideoRenderer` draws the picture. A file
/// gets here only through the static gate (`EmbeddedPlayback.softwareDecodes`);
/// it must also pass a speed check before anything is heard, and keep up while
/// it plays. Whenever it cannot, the page is told and goes back to the
/// conversion path.
extension PlaybackSession {
    /// Playback that is asked for waits: the speed check runs, or the picture
    /// cannot be drawn and the page is about to close the player.
    var holdsPlaybackForPicture: Bool { isCheckingSoftwarePlayback || softwarePlaybackGaveUp }

    /// Measures how fast this Mac decodes the file, from the keyframe at the
    /// place playback starts. nil when it is too slow or the track cannot be read.
    nonisolated static func checkSoftwarePlayback(_ asset: AVAsset, at seconds: Double) async -> VideoTrackInfo? {
        guard let info = try? await VideoTrackInfo.load(asset), info.isAV1, info.timeline.isSupported else {
            DiagnosticLog.shared.info("software playback: the track cannot be read", category: "player")
            return nil
        }
        let start = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        let result = await Task.detached(priority: .userInitiated) {
            SoftwareDecodeSpeedProbe.measure(asset: asset, info: info, at: start)
        }.value
        let factor = result?.realTimeFactor ?? 0
        DiagnosticLog.shared.info(
            "software playback: decodes at \(String(format: "%.2f", factor))x real time", category: "player"
        )
        return factor >= SoftwareDecodeSpeedProbe.minimumRealTimeFactor ? info : nil
    }

    private func checkSoftwarePlayback(of player: AVPlayer) {
        guard let asset = player.currentItem?.asset else { return softwarePlaybackFailed("no item") }
        isCheckingSoftwarePlayback = true
        updateSoftwareActivity()
        let generation = softwareGeneration
        let check = softwarePlaybackCheck
        let from = pendingStart?.seconds ?? 0
        // Held until the check ends (a second or so), so a page closed meanwhile
        // still gives the conversions their speed back.
        Task { [self] in
            let info = await check(asset, from)
            guard generation == self.softwareGeneration else { return }
            self.isCheckingSoftwarePlayback = false
            defer { self.updateSoftwareActivity() }
            guard let info else { return self.softwarePlaybackFailed("too slow for this Mac") }
            self.softwareInfo = info
            self.updateVideoSize(
                VideoGeometry(naturalSize: info.naturalSize, preferredTransform: info.preferredTransform).displaySize
            )
            self.startSoftwarePictureIfReady()
            if self.pendingStart == nil, self.itemIsReady { self.beginPlaybackIfAsked() }
        }
    }

    /// Starts drawing once the file passed the check, the item can play and the
    /// picture is on screen.
    private func startSoftwarePictureIfReady() {
        guard decodesInSoftware, softwareRenderer == nil, !softwarePlaybackGaveUp, viewIsAttached,
              itemIsReady, let info = softwareInfo, let item = player?.currentItem else { return }
        let renderer = makeSoftwareRenderer(item, info)
        // The callbacks come on the decode thread.
        renderer.onCannotKeepUp = { [weak self, weak renderer] reason in
            Task { @MainActor [weak self] in
                guard let self, let renderer, renderer === self.softwareRenderer else { return }
                self.softwarePlaybackFailed("cannot keep up: \(reason)")
            }
        }
        renderer.onFailure = { [weak self, weak renderer] failure in
            Task { @MainActor [weak self] in
                guard let self, let renderer, renderer === self.softwareRenderer else { return }
                // No path in the log.
                self.softwarePlaybackFailed(LinkFailureClassifier.sanitizedReason(failure.description))
            }
        }
        renderer.onPictureCurrent = { [weak self, weak renderer] start, end in
            let start = start.seconds, end = end.seconds
            Task { @MainActor [weak self] in
                guard let self, let renderer, renderer === self.softwareRenderer else { return }
                self.pictureIsCurrent(from: start, to: end)
            }
        }
        guard renderer.start() else {
            // The item has no clock yet: try again in a moment.
            let generation = softwareGeneration
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, generation == self.softwareGeneration else { return }
                self.startSoftwarePictureIfReady()
            }
            return
        }
        softwareRenderer = renderer
        onSoftwareRendererChange?()
        updateSoftwareActivity()
    }

    /// Stops drawing: the picture left the screen, or another file opens. The
    /// renderer's decode thread would otherwise keep it, and its frames, alive.
    private func stopSoftwarePicture() {
        releaseHeldSeek(playing: (player?.rate ?? 0) != 0)
        shownPicture = nil
        if let renderer = softwareRenderer {
            renderer.stop()
            softwareRenderer = nil
            onSoftwareRendererChange?()
        }
        updateSoftwareActivity()
    }

    /// Another file opens: everything about the software picture starts over.
    private func resetSoftwarePicture() {
        stopSoftwarePicture()
        softwareGeneration += 1
        softwareInfo = nil
        isCheckingSoftwarePlayback = false
        softwarePlaybackGaveUp = false
        updateSoftwareActivity()
    }

    /// The app cannot draw this file here: the renderer stops and the page
    /// takes the file for one the system cannot decode.
    func softwarePlaybackFailed(_ reason: String) {
        DiagnosticLog.shared.info("software playback stopped: \(reason)", category: "player")
        softwarePlaybackGaveUp = true
        isCheckingSoftwarePlayback = false
        playsAfterStart = false
        stopSoftwarePicture()
        player?.pause()
        if let openIdentity { onSoftwarePlaybackFailed?(openIdentity) }
    }

    // MARK: Seeking while playing

    /// Holds the player at rate 0 for the seek to `target`. Keep the ordinary
    /// timeout recovery for a running renderer, but never start with no queued
    /// picture at all after the software fallback has already admitted the file.
    private func holdForPicture(at target: Double, player: AVPlayer) {
        heldSeekGeneration += 1
        heldSeekTarget = target
        let generation = heldSeekGeneration
        player.rate = 0
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.heldSeekTimeout))
            guard let self, generation == self.heldSeekGeneration else { return }
            if Self.softwarePictureTimeoutRequiresFallback(
                decodesInSoftware: self.decodesInSoftware, viewIsAttached: self.viewIsAttached,
                hasQueuedPicture: self.shownPicture != nil
            ) {
                self.softwarePlaybackFailed("no software frame queued before the playback deadline")
            } else {
                self.releaseHeldSeek(playing: true)
            }
        }
    }

    static func softwarePictureTimeoutRequiresFallback(
        decodesInSoftware: Bool, viewIsAttached: Bool, hasQueuedPicture: Bool
    ) -> Bool {
        decodesInSoftware && viewIsAttached && !hasQueuedPicture
    }

    /// The renderer has reported queue evidence for the interval.
    func pictureIsCurrent(from start: Double, to end: Double) {
        shownPicture = (start, end)
        guard let heldSeekTarget, Self.pictureShows(heldSeekTarget, from: start, to: end) else { return }
        releaseHeldSeek(playing: true)
    }

    /// The picture from `start` to `end` is the one for `target`. A frame
    /// lasts its whole duration: in a slideshow or a still screen recording
    /// it can start a second or more before the target and still be it.
    static func pictureShows(_ target: Double, from start: Double, to end: Double) -> Bool {
        guard target.isFinite, start.isFinite else { return false }
        let end = end.isFinite ? max(start, end) : start
        return target >= start - heldSeekTolerance && target <= end + heldSeekTolerance
    }

    /// Ends a held seek: plays on, or (a pause, a hidden window) stays paused
    /// and says so.
    private func releaseHeldSeek(playing: Bool) {
        guard heldSeekTarget != nil else { return }
        heldSeekTarget = nil
        heldSeekGeneration += 1
        if playing {
            player?.play()
        } else if isPlaying {
            isPlaying = false
            playbackPaused()
            updateSoftwareActivity()
        }
    }

    // MARK: Activity

    /// While the app draws a video and it plays, background conversions are
    /// lowered and the display stays awake: the system only keeps it awake for
    /// a picture it draws itself. Conversions are lowered during the speed
    /// check too: a conversion decoding on every core would make the file
    /// seem too slow for this Mac.
    private func updateSoftwareActivity() {
        let playing = softwareRenderer != nil && isPlaying
        if playing != keepsDisplayAwake {
            keepsDisplayAwake = playing
            if playing {
                displaySleepActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Playing a video"
                )
            } else if let displaySleepActivity {
                ProcessInfo.processInfo.endActivity(displaySleepActivity)
                self.displaySleepActivity = nil
            }
        }
        let active = playing || isCheckingSoftwarePlayback
        guard active != softwareActivityReported else { return }
        softwareActivityReported = active
        onSoftwarePlaybackActivity?(active)
    }
}
