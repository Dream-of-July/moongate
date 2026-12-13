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

    // MARK: Screen text and glosses

    /// The on-screen translations and term glosses read for this video.
    private(set) var screenText: ScreenTextDocument?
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
    /// Each cue's translation with its gloss, for the whole video.
    private var glossTexts: [SubtitleDocument.CueKey: String] = [:]

    /// On-screen translations need a picture; they do not need subtitles.
    var canToggleScreenText: Bool { player != nil && hasScreenText }
    var canToggleGlosses: Bool { canSwitchMode && hasGlosses }

    /// The current cue's translation with a term's explanation in it, when
    /// this cue carries one and glosses are shown in this mode.
    var currentGlossedTranslation: String? {
        guard showsGlosses, mode.showsGlosses, !glossTexts.isEmpty,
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
    /// How often the labels and the glosses were planned (tests).
    @ObservationIgnored private(set) var screenPlanCount = 0
    @ObservationIgnored private(set) var glossPlanCount = 0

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
    static let screenTextKey = ScreenTextPreferences.showsScreenTextKey
    static let glossesKey = ScreenTextPreferences.showsGlossesKey
    static let observerInterval = CMTime(value: 1, timescale: 30)

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Both layers are on until the person turns them off.
        showsScreenText = defaults.object(forKey: Self.screenTextKey) as? Bool ?? true
        showsGlosses = defaults.object(forKey: Self.glossesKey) as? Bool ?? true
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
        // Labels are placed for the picture's proportions.
        planLayers()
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
        updateScreenLabels(at: seconds)
    }

    /// Publishes the labels on screen only when one came or went.
    private func updateScreenLabels(at seconds: Double) {
        guard !screenTimeline.isActiveSet(activeScreenIndices, at: seconds) else { return }
        activeScreenIndices = screenTimeline.activeIndices(at: seconds)
        activeScreenLabels = screenTimeline.entries(activeScreenIndices)
    }

    private var currentTime: Double {
        let time = player?.currentTime().seconds ?? 0
        return time.isFinite ? time : 0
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

    /// Reads the subtitle, and the screen text beside it, off the main thread
    /// when `key` (the version, its subtitle files and its screen text file)
    /// changed. Neither closure may touch the main actor.
    func loadSubtitle(
        key: String,
        screenText loadScreenText: @escaping @Sendable () -> ScreenTextDocument? = { nil },
        _ load: @escaping @Sendable () -> SubtitleDocument?
    ) {
        guard key != subtitleKey else { return }
        subtitleKey = key
        loadTask?.cancel()
        if document == nil { subtitleState = .loading }
        loadTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { (load(), loadScreenText()) }.value
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.loadTask = nil
            self.screenText = loaded.1
            self.applyDocument(loaded.0)
            self.planLayers(screen: true, glosses: true)
        }
    }

    func setDocument(_ document: SubtitleDocument?) {
        applyDocument(document)
        // A corrected cue may gain or lose its gloss; the labels stay.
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
        self.screenText = screenText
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
        if screen || layoutChanged { planScreenLabels(layout) }
        if glosses || layoutChanged { planGlosses(layout) }
    }

    private func planScreenLabels(_ layout: SubtitleLayout) {
        if let screenText, !screenText.items.isEmpty {
            screenPlanCount += 1
            screenTimeline = ScreenTextTimeline(
                labels: ScreenTextPlacement.plan(items: screenText.items, layout: layout).labels
            )
        } else {
            screenTimeline = .empty
        }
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
