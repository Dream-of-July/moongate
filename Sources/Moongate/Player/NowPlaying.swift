import AppKit
import AVFoundation
import Combine
import MediaPlayer

/// The system's Now Playing for the open video: its title, cover, length and
/// place in Control Center, and the media keys and remote commands that act
/// on it. AVKit's own updating is off (`NativeVideoPlayer`): it knows neither
/// the title the library shows nor the cover.
@MainActor
final class NowPlayingController {
    private weak var session: PlaybackSession?
    private weak var player: AVPlayer?
    private var title = ""
    private var artwork: MPMediaItemArtwork?
    private var observations: [NSKeyValueObservation] = []
    private var jumpObserver: AnyCancellable?
    private var targets: [(MPRemoteCommand, Any)] = []

    private var center: MPNowPlayingInfoCenter { .default() }

    /// The page whose video Control Center shows. Going from one video
    /// straight to another, the new page can come in before the old one has
    /// gone; the old one's `stop` must not clear what the new one put there.
    private(set) static weak var owner: NowPlayingController?

    var ownsNowPlaying: Bool { Self.owner === self }

    /// Follows the session's player, a new one too when another file of the
    /// video opens.
    func follow(_ session: PlaybackSession, title: String) {
        self.session = session
        self.title = title
        Self.owner = self
        if targets.isEmpty { addCommands() }
        guard session.player !== player else { return refresh() }
        observe(session.player)
        refresh()
    }

    func setArtwork(_ image: NSImage?) {
        artwork = image.map { image in
            MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        refresh()
    }

    /// The page is gone: nothing of it stays in Control Center.
    func stop() {
        let commands = targets.map(\.0)
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        observations = []
        jumpObserver = nil
        player = nil
        session = nil
        guard ownsNowPlaying else { return }
        Self.owner = nil
        // No video left: the media keys go back to other apps.
        for command in commands { command.isEnabled = false }
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }

    private func observe(_ player: AVPlayer?) {
        self.player = player
        observations = []
        jumpObserver = nil
        guard let player else { return }
        let changed: @Sendable (AVPlayer) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        observations = [
            player.observe(\.timeControlStatus, options: [.new]) { player, _ in changed(player) },
            player.observe(\.rate, options: [.new]) { player, _ in changed(player) },
            // Ready: the length is known.
            player.observe(\.currentItem?.status, options: [.new]) { player, _ in changed(player) },
        ]
        // A seek, from the bar, the transcript or a command, moves the place.
        jumpObserver = NotificationCenter.default
            .publisher(for: AVPlayerItem.timeJumpedNotification)
            .sink { [weak self, weak player] note in
                guard let item = note.object as? AVPlayerItem, item === player?.currentItem else { return }
                Task { @MainActor [weak self] in self?.refresh() }
            }
    }

    private func refresh() {
        guard ownsNowPlaying else { return }
        guard let player, session != nil else {
            center.nowPlayingInfo = nil
            return
        }
        let itemDuration = player.currentItem?.duration.seconds
        center.nowPlayingInfo = NowPlayingInfo.make(
            title: title,
            duration: session?.duration ?? itemDuration,
            elapsed: player.currentTime().seconds,
            rate: player.rate,
            defaultRate: player.defaultRate,
            artwork: artwork
        )
        center.playbackState = player.timeControlStatus == .paused ? .paused : .playing
    }

    // MARK: Commands

    private func addCommands() {
        let commands = MPRemoteCommandCenter.shared()
        add(commands.playCommand, .play)
        add(commands.pauseCommand, .pause)
        add(commands.togglePlayPauseCommand, .toggle)
        commands.skipForwardCommand.preferredIntervals = [NSNumber(value: NowPlayingCommand.skipSeconds)]
        commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: NowPlayingCommand.skipSeconds)]
        add(commands.skipForwardCommand, .skipForward)
        add(commands.skipBackwardCommand, .skipBack)
        // The previous and next track keys go by line, as the Controls menu's items do.
        add(commands.nextTrackCommand, .nextLine)
        add(commands.previousTrackCommand, .previousLine)
        let position = commands.changePlaybackPositionCommand
        position.isEnabled = true
        let target = position.addTarget { [weak self] event in
            guard let seconds = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in self?.session?.seek(to: seconds) }
            return .success
        }
        targets.append((position, target))
    }

    private func add(_ command: MPRemoteCommand, _ action: NowPlayingCommand) {
        command.isEnabled = true
        let target = command.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let session = self?.session else { return }
                action.perform(on: session)
            }
            return .success
        }
        targets.append((command, target))
    }
}

/// A media key or a remote command, and what it does to the open video.
enum NowPlayingCommand: Equatable {
    case play, pause, toggle, skipForward, skipBack, nextLine, previousLine

    static let skipSeconds: Double = 10

    @MainActor
    func perform(on session: PlaybackSession) {
        switch self {
        case .play: session.startPlayback()
        case .pause: session.pause()
        case .toggle: session.togglePlayback()
        case .skipForward: session.skip(by: Self.skipSeconds)
        case .skipBack: session.skip(by: -Self.skipSeconds)
        // Without lines, the track keys skip as the skip keys do.
        case .nextLine:
            session.canStepLines ? session.stepLine(forward: true) : session.skip(by: Self.skipSeconds)
        case .previousLine:
            session.canStepLines ? session.stepLine(forward: false) : session.skip(by: -Self.skipSeconds)
        }
    }
}

/// What Control Center shows of the open video.
enum NowPlayingInfo {
    static func make(
        title: String, duration: Double?, elapsed: Double, rate: Float, defaultRate: Float,
        artwork: MPMediaItemArtwork?
    ) -> [String: Any] {
        let place: Double = elapsed.isFinite ? max(0, elapsed) : 0
        let defaultRate: Double = defaultRate > 0 ? Double(defaultRate) : 1
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: place,
            MPNowPlayingInfoPropertyPlaybackRate: Double(rate),
            MPNowPlayingInfoPropertyDefaultPlaybackRate: defaultRate,
        ]
        if let duration, duration.isFinite, duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        return info
    }
}
