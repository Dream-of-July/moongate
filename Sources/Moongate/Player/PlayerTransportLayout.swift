import AppKit
import SwiftUI

/// The bar's controls. Also names them for keyboard and VoiceOver focus.
enum PlayerTransportControl: Hashable {
    case scrubber
    case mute, volume
    case previousLine, skipBack, play, skipForward, nextLine
    case subtitles, speed, airPlay, transcript, fullScreen
}

/// Sizes and contents of the bar at one width of the picture. Pure, so that
/// "nothing is squeezed or cut off" is checked without drawing.
///
/// Play stays on the bar's centre line, so both sides get the same room. When
/// the wider side does not fit, controls leave in `dropOrder`; what leaves is
/// still in the menu bar, except AirPlay, which Control Center has.
struct PlayerTransportLayout: Equatable {
    /// Gap to the picture's edges at the sides. The page uses the same below.
    static let margin = Spacing.xl
    /// Wider than this the track gets long and the pointer travels far.
    static let maximumWidth: CGFloat = 800
    /// Below this the buttons take their compact size.
    static let regularWidth: CGFloat = 620

    /// The least needed first. Progress, play, the ten-second skips, subtitles
    /// and full screen never leave.
    static let dropOrder: [PlayerTransportControl] = [.airPlay, .nextLine, .speed, .volume, .transcript]

    /// 1 up to a 1400 pt picture, 1.4 from 2800 pt: a big screen is watched
    /// from further away.
    let scale: CGFloat
    let width: CGFloat
    let isCompact: Bool
    private(set) var controls: Set<PlayerTransportControl>

    init(availableWidth: CGFloat, canStepLines: Bool, canAirPlay: Bool) {
        scale = min(max(1 + (availableWidth - 1400) / 1400 * 0.4, 1), 1.4)
        width = max(0, min(availableWidth - Self.margin * 2, Self.maximumWidth * scale))
        isCompact = width < Self.regularWidth
        controls = [.scrubber, .mute, .volume, .skipBack, .play, .skipForward, .subtitles, .speed, .transcript, .fullScreen]
        if canStepLines { controls.formUnion([.previousLine, .nextLine]) }
        if canAirPlay { controls.insert(.airPlay) }

        for control in Self.dropOrder where controls.contains(control) {
            guard requiredWidth > width else { break }
            // A control on the shorter side would leave for nothing.
            var without = self
            without.controls.remove(control)
            if control == .nextLine { without.controls.remove(.previousLine) }
            if without.requiredWidth < requiredWidth { controls = without.controls }
        }
        // Narrower still, play leaves the centre line and the left side empties.
        if requiredWidth > width, horizontalPadding * 2 + leadingWidth + centerWidth + trailingWidth > width {
            controls.subtract([.mute, .volume])
        }
    }

    func shows(_ control: PlayerTransportControl) -> Bool { controls.contains(control) }

    // MARK: Sizes

    var buttonSize: CGFloat { (isCompact ? 30 : 34) * scale }
    var playSize: CGFloat { (isCompact ? 40 : 44) * scale }
    /// Room for "1.25×". At 1× the button is as wide as the others, but this
    /// room is kept for it, so choosing a speed never makes a control leave.
    var speedWidth: CGFloat { (isCompact ? 40 : 44) * scale }
    var volumeWidth: CGFloat { (isCompact ? 64 : 88) * scale }
    var symbolSize: CGFloat { (isCompact ? 15 : 16) * scale }
    var playSymbolSize: CGFloat { (isCompact ? 24 : 27) * scale }
    var textSize: CGFloat { 12 * scale }
    var lineTextSize: CGFloat { 15 * scale }
    var spacing: CGFloat { isCompact ? 0 : Spacing.xxs * scale }
    /// The scrubber's row: tall enough to press without aiming.
    var scrubberHeight: CGFloat { 28 * scale }
    var horizontalPadding: CGFloat { (isCompact ? Spacing.md : 10) * scale }
    /// The times line up with the symbols under them, not with the buttons' edges.
    var timeInset: CGFloat { (isCompact ? 7 : Spacing.md) * scale }
    /// The three groups stay apart.
    var groupGap: CGFloat { Spacing.lg * scale }
    var verticalPadding: CGFloat { Spacing.md * scale }
    /// Concentric with the buttons in the corners.
    var cornerRadius: CGFloat { 24 * scale }
    var height: CGFloat { verticalPadding * 2 + scrubberHeight + playSize }
    var previewGap: CGFloat { Spacing.md * scale }
    var previewMaximumWidth: CGFloat { min(width, 420 * scale) }

    /// The preview's picture in the video's own proportions: about a quarter
    /// of the bar's width, and never so high that it leaves a small window.
    func previewPicture(for video: CGSize?) -> CGSize {
        let limit = CGSize(width: min(max(width * 0.36, 128), 256) * scale, height: min(max(width * 0.24, 84), 176) * scale)
        let video = video.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil } ?? CGSize(width: 16, height: 9)
        let fit = min(limit.width / video.width, limit.height / video.height)
        return CGSize(width: (video.width * fit).rounded(), height: (video.height * fit).rounded())
    }

    // MARK: Fit

    var leadingWidth: CGFloat {
        (shows(.mute) ? buttonSize : 0) + (shows(.volume) ? volumeWidth + Spacing.xs * scale : 0)
    }

    var centerWidth: CGFloat {
        let sides = [PlayerTransportControl.previousLine, .skipBack, .skipForward, .nextLine].filter(shows).count
        return playSize + CGFloat(sides) * (buttonSize + spacing)
    }

    var trailingWidth: CGFloat {
        let buttons = [PlayerTransportControl.subtitles, .airPlay, .transcript, .fullScreen].filter(shows).count
        let speed = shows(.speed) ? speedWidth + spacing : 0
        return CGFloat(buttons) * buttonSize + CGFloat(buttons - 1) * spacing + speed
    }

    var requiredWidth: CGFloat {
        horizontalPadding * 2 + centerWidth + (groupGap + max(leadingWidth, trailingWidth)) * 2
    }
}

/// The numbers the bar writes and reads aloud.
enum PlayerTransportText {
    static let unknown = "--:--"

    /// The whole seconds left, so that both labels change together and add up.
    static func remaining(_ seconds: Double, of duration: Double) -> String {
        let left = max(0, duration.rounded(.down) - max(0, seconds).rounded(.down))
        return "\u{2212}" + Transcript.timeLabel(left)
    }

    static func speed(_ rate: Float) -> String {
        Double(rate).formatted(.number.precision(.fractionLength(0 ... 2)).locale(Locale(identifier: "en_US_POSIX"))) + "×"
    }

    /// What `PlayerTransportActions.lineText` returns for a line shown in two
    /// languages: each on one line, the translation first. The preview draws
    /// the first as the main one.
    static func line(translation: String?, original: String?) -> String? {
        let lines = [translation, original].compactMap { text in
            text.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
        }.filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    static func help(_ name: String, shortcut: String?) -> String {
        shortcut.map { "\(name) (\($0))" } ?? name
    }
}

/// Keeps the preview over the pointer but inside the bar's two ends.
enum PlayerTransportPreviewPosition {
    static func centre(pointer: CGFloat, preview: CGFloat, bar: CGFloat) -> CGFloat {
        guard preview < bar else { return bar / 2 }
        return min(max(pointer, preview / 2), bar - preview / 2)
    }
}

/// What the bar asks the controls to stay for. Reports each reason once when
/// it begins and once when it ends, and gives all of them back when the bar
/// goes, so that a control removed in mid-use cannot keep them for good.
@MainActor
final class PlayerTransportHolds {
    private var reasons: Set<PlayerControlsHold> = []
    private var openMenus: Set<ObjectIdentifier> = []
    /// The window the bar is in, to tell its menus from other windows'.
    weak var window: NSWindow?
    var report: (PlayerControlsHold, Bool) -> Void = { _, _ in }

    func set(_ reason: PlayerControlsHold, _ isOn: Bool) {
        guard reasons.contains(reason) != isOn else { return }
        if isOn { reasons.insert(reason) } else { reasons.remove(reason) }
        report(reason, isOn)
    }

    func menu(_ menu: AnyObject, isOpen: Bool) {
        if isOpen { openMenus.insert(ObjectIdentifier(menu)) } else { openMenus.remove(ObjectIdentifier(menu)) }
        set(.menu, !openMenus.isEmpty)
    }

    func releaseAll() {
        openMenus = []
        for reason in reasons { set(reason, false) }
    }
}

struct PlayerTransportWindowReader: NSViewRepresentable {
    let holds: PlayerTransportHolds

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.holds = holds
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        weak var holds: PlayerTransportHolds?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            holds?.window = window
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
