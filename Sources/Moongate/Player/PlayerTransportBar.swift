import AppKit
import AVKit
import MoongateCore
import SwiftUI

/// The player's one control bar: a sheet of glass at the bottom of the
/// picture. The first row is time, the second is sound, playback, and what
/// the video is watched with. Over the pointer on the scrubber stands the
/// picture there with the line said at it, so a place is found by both.
///
/// Only the time row and the preview follow the clock and the pointer; the
/// rest redraws when `state` changes.
struct PlayerTransportBar<SubtitleControl: View>: View {
    let state: PlayerTransportState
    let clock: PlayerClock
    let actions: PlayerTransportActions
    /// Width of the picture area the bar sits in, to choose its layout.
    let availableWidth: CGFloat
    /// Reports a reason for the controls to stay (true) or its end (false).
    let hold: (PlayerControlsHold, Bool) -> Void
    /// The subtitle menu, which the page builds from its session.
    @ViewBuilder let subtitleControl: () -> SubtitleControl

    @State private var holds = PlayerTransportHolds()
    @State private var preview = PlayerTransportPreview()
    @FocusState private var focus: PlayerTransportControl?
    @AccessibilityFocusState private var voiceOver: PlayerTransportControl?
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        let _ = holds.report = hold
        let layout = PlayerTransportLayout(
            availableWidth: availableWidth, canStepLines: state.canStepLines, canAirPlay: state.canAirPlay
        )
        VStack(spacing: 0) {
            PlayerTransportTimeRow(
                clock: clock, duration: state.duration, layout: layout, actions: actions, preview: preview,
                isFocused: focus == .scrubber, holdDrag: { [holds] in holds.set(.drag, $0) }
            )
            .modifier(control(.scrubber))

            HStack(spacing: 0) {
                leading(layout).frame(maxWidth: .infinity, alignment: .leading)
                center(layout)
                trailing(layout).frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(height: layout.playSize)
        }
        .padding(.horizontal, layout.horizontalPadding)
        .padding(.vertical, layout.verticalPadding)
        .frame(width: layout.width)
        .foregroundStyle(.white)
        .modifier(PlayerTransportSurface(cornerRadius: layout.cornerRadius))
        .overlay(alignment: .bottom) {
            PlayerTransportPreviewLayer(preview: preview, layout: layout, actions: actions) { [holds] in
                holds.set(.preview, $0)
            }
        }
        .environment(\.colorScheme, .dark)
        .allowsWindowActivationEvents(true)
        .background(PlayerTransportWindowReader(holds: holds))
        .onHover { holds.set(.hover, $0) }
        .onChange(of: focus) { _, focus in
            holds.set(.focus, focus != nil)
            holds.set(.volumeFocus, focus == .volume)
            holds.set(.buttonFocus, focus != nil && focus != .volume && focus != .scrubber)
        }
        .onChange(of: voiceOver != nil) { _, isFocused in holds.set(.accessibility, isFocused) }
        // SwiftUI does not say when a `Menu` opens. Any menu while this window
        // is in front is the player's, except the menu bar's.
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { note in
            guard holds.window?.isKeyWindow == true, let menu = note.object as? NSMenu, menu !== NSApp.mainMenu, menu.supermenu == nil
            else { return }
            holds.menu(menu, isOpen: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { note in
            if let menu = note.object as? NSMenu { holds.menu(menu, isOpen: false) }
        }
        .onDisappear {
            holds.releaseAll()
            preview.place = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localizer.t(L.Playback.menu))
    }

    // MARK: Sound

    private func leading(_ layout: PlayerTransportLayout) -> some View {
        HStack(spacing: Spacing.xs * layout.scale) {
            if layout.shows(.mute) {
                button(
                    .mute, state.isMuted ? L.Playback.unmute : L.Playback.mute, shortcut: "M",
                    symbol: state.isMuted || state.volume <= 0 ? "speaker.slash.fill" : "speaker.wave.3.fill",
                    // One symbol whose waves dim, so the button keeps its width.
                    level: state.volume, layout, action: actions.toggleMute
                )
            }
            if layout.shows(.volume) {
                PlayerTransportVolume(
                    volume: state.isMuted ? 0 : state.volume, layout: layout, isFocused: focus == .volume,
                    setVolume: setVolume, holdDrag: { [holds] in holds.set(.drag, $0) }
                )
                .modifier(control(.volume))
            }
        }
    }

    /// Muted, the slider is drawn at zero and turning it up is heard. The
    /// engine unmutes when the volume rises, so it starts from zero too, not
    /// from the louder volume it keeps for Unmute.
    private func setVolume(_ volume: Double) {
        if state.isMuted, volume > 0 { actions.setVolume(0) }
        actions.setVolume(volume)
    }

    // MARK: Playback

    private func center(_ layout: PlayerTransportLayout) -> some View {
        HStack(spacing: layout.spacing) {
            if layout.shows(.previousLine) {
                button(.previousLine, L.Playback.previousLine, shortcut: "⌥←", layout) { actions.stepLine(false) } label: {
                    stepSymbol(forward: false, layout)
                }
            }
            if layout.shows(.skipBack) {
                button(.skipBack, L.Playback.skipBack, shortcut: "←", symbol: "gobackward.10", layout) { actions.skip(-10) }
            }
            play(layout)
            if layout.shows(.skipForward) {
                button(.skipForward, L.Playback.skipForward, shortcut: "→", symbol: "goforward.10", layout) { actions.skip(10) }
            }
            if layout.shows(.nextLine) {
                button(.nextLine, L.Playback.nextLine, shortcut: "⌥→", layout) { actions.stepLine(true) } label: {
                    stepSymbol(forward: true, layout)
                }
            }
        }
    }

    /// The subtitle button's own bubble with a direction. The usual symbols
    /// for previous and next mean another video in every player. Lighter than
    /// the skips beside it.
    private func stepSymbol(forward: Bool, _ layout: PlayerTransportLayout) -> some View {
        HStack(spacing: 1.5 * layout.scale) {
            if !forward { stepChevron("chevron.left", layout) }
            Image(systemName: "captions.bubble").font(.system(size: layout.symbolSize - 3 * layout.scale))
            if forward { stepChevron("chevron.right", layout) }
        }
    }

    private func stepChevron(_ name: String, _ layout: PlayerTransportLayout) -> some View {
        Image(systemName: name).font(.system(size: 9 * layout.scale, weight: .semibold))
    }

    private func play(_ layout: PlayerTransportLayout) -> some View {
        let name = localizer.t(state.isPlaying ? L.Playback.pause : L.Playback.play)
        return Button(action: actions.togglePlayback) {
            Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: layout.playSymbolSize))
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(PlayerTransportButtonStyle(width: layout.playSize, height: layout.playSize))
        .help(PlayerTransportText.help(name, shortcut: localizer.t(L.Playback.spaceKey)))
        .accessibilityLabel(name)
        .modifier(control(.play))
    }

    // MARK: Watching

    private func trailing(_ layout: PlayerTransportLayout) -> some View {
        HStack(spacing: layout.spacing) {
            subtitleControl()
                .labelStyle(.iconOnly)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(PlayerTransportButtonStyle(width: layout.buttonSize, height: layout.buttonSize))
                .font(.system(size: layout.symbolSize, weight: .medium))
                .modifier(control(.subtitles))
            if layout.shows(.speed) { speed(layout) }
            if layout.shows(.airPlay) {
                PlayerTransportRoutePicker(help: localizer.t(L.Playback.airPlay)) { [holds] in holds.menu($0, isOpen: $1) }
                    .frame(width: layout.buttonSize, height: layout.buttonSize)
                    .accessibilityLabel(localizer.t(L.Playback.airPlay))
                    .modifier(control(.airPlay))
            }
            if layout.shows(.transcript) {
                button(
                    .transcript, state.showsTranscript ? L.Subtitles.hideTranscript : L.Subtitles.showTranscript, shortcut: nil,
                    symbol: "text.quote", isOn: state.showsTranscript, layout, action: actions.toggleTranscript
                )
            }
            button(
                .fullScreen, state.isFullScreen ? L.Playback.exitFullScreen : L.Playback.enterFullScreen, shortcut: "F",
                symbol: state.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                layout, action: actions.toggleFullScreen
            )
        }
    }

    private func speed(_ layout: PlayerTransportLayout) -> some View {
        Menu {
            ForEach(AVPlaybackSpeed.systemDefaultSpeeds, id: \.rate) { speed in
                Toggle(PlayerTransportText.speed(speed.rate), isOn: Binding(
                    get: { state.speed == speed.rate },
                    set: { if $0 { actions.setSpeed(speed.rate) } }
                ))
            }
        } label: {
            if state.speed == 1 {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: layout.symbolSize, weight: .medium))
            } else {
                Text(PlayerTransportText.speed(state.speed))
                    .font(.system(size: layout.textSize, weight: .semibold).monospacedDigit())
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(PlayerTransportButtonStyle(width: state.speed == 1 ? layout.buttonSize : layout.speedWidth, height: layout.buttonSize))
        .help(localizer.t(L.Playback.speed))
        .accessibilityLabel(localizer.t(L.Playback.speed))
        .accessibilityValue(PlayerTransportText.speed(state.speed))
        .modifier(control(.speed))
    }

    // MARK: Parts

    private func button(
        _ id: PlayerTransportControl, _ nameKey: String, shortcut: String?, symbol: String, level: Double? = nil,
        isOn: Bool = false, _ layout: PlayerTransportLayout, action: @escaping () -> Void
    ) -> some View {
        button(id, nameKey, shortcut: shortcut, isOn: isOn, layout, action: action) {
            Image(systemName: symbol, variableValue: level)
                .font(.system(size: layout.symbolSize, weight: .medium))
        }
    }

    private func button(
        _ id: PlayerTransportControl, _ nameKey: String, shortcut: String?, isOn: Bool = false,
        _ layout: PlayerTransportLayout, action: @escaping () -> Void, @ViewBuilder label: () -> some View
    ) -> some View {
        let name = localizer.t(nameKey)
        return Button(action: action, label: label)
        .buttonStyle(PlayerTransportButtonStyle(width: layout.buttonSize, height: layout.buttonSize, isOn: isOn))
        .help(PlayerTransportText.help(name, shortcut: shortcut))
        .accessibilityLabel(name)
        .modifier(control(id))
    }

    private func control(_ id: PlayerTransportControl) -> PlayerTransportFocus {
        PlayerTransportFocus(id: id, focus: $focus, voiceOver: $voiceOver)
    }
}

private struct PlayerTransportFocus: ViewModifier {
    let id: PlayerTransportControl
    let focus: FocusState<PlayerTransportControl?>.Binding
    let voiceOver: AccessibilityFocusState<PlayerTransportControl?>.Binding

    func body(content: Content) -> some View {
        content.focused(focus, equals: id).accessibilityFocused(voiceOver, equals: id)
    }
}

// MARK: - Surface

/// Glass darkened enough for white symbols on a white picture, or the solid
/// plate that replaces it under Reduce Transparency.
struct PlayerTransportSurface: ViewModifier {
    /// Black between the glass and the symbols. White on it is 7:1 over a
    /// white picture or white stripes, measured at the brightest point; the
    /// glass's own dark tint stops at 2.2:1 there, however strong.
    static let dim = 0.45

    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let look = FeedbackLook(reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased)
        Group {
            if look.usesGlass {
                content.background(.black.opacity(Self.dim), in: shape).glassEffect(.regular, in: shape)
            } else {
                content.background(Color(nsColor: .windowBackgroundColor), in: shape)
            }
        }
        .overlay {
            if look.showsBorder {
                shape.strokeBorder(.white.opacity(look.increasedContrast ? 0.7 : 0.25), lineWidth: look.borderWidth)
            }
        }
    }
}

// MARK: - Time

/// Where the pointer, or the held thumb, is over the scrubber.
@MainActor
@Observable
final class PlayerTransportPreview {
    struct Place: Equatable {
        var seconds: Double
        /// In the bar's own width.
        var x: CGFloat
    }

    var place: Place?
}

private struct PlayerTransportTimeRow: View {
    let clock: PlayerClock
    let duration: Double?
    let layout: PlayerTransportLayout
    let actions: PlayerTransportActions
    let preview: PlayerTransportPreview
    let isFocused: Bool
    let holdDrag: (Bool) -> Void
    /// The thumb while held, ahead of the clock's next tick.
    @State private var held: Double?
    @State private var isHovered = false
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        let seconds = held ?? clock.seconds
        let length = duration.flatMap { $0 > 0 ? $0 : nil }
        HStack(spacing: Spacing.md * layout.scale) {
            label(Transcript.timeLabel(seconds), alignment: .leading)
            PlayerTransportTrack(
                fraction: length.map { seconds / $0 } ?? 0, isActive: isHovered || held != nil || isFocused, scale: layout.scale
            )
            .overlay {
                PlayerTransportTrackInput(hover: hover, drag: drag)
            }
            label(length.map { PlayerTransportText.remaining(seconds, of: $0) } ?? PlayerTransportText.unknown, alignment: .trailing)
        }
        .padding(.horizontal, layout.timeInset)
        .frame(height: layout.scrubberHeight)
        .disabled(length == nil)
        .contentShape(.focusEffect, .capsule)
        .focusable(length != nil, interactions: .activate)
        .onKeyPress(.leftArrow) { step(-10) }
        .onKeyPress(.rightArrow) { step(10) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(localizer.t(L.Playback.position))
        .accessibilityValue(length.map { "\(Transcript.timeLabel(seconds)) / \(Transcript.timeLabel($0))" } ?? Transcript.timeLabel(seconds))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: _ = step(10)
            case .decrement: _ = step(-10)
            @unknown default: break
            }
        }
    }

    /// As wide as the longest time of this video, so the track keeps its ends.
    private func label(_ text: String, alignment: Alignment) -> some View {
        Text(text)
            .fixedSize()
            .frame(width: labelWidth, alignment: alignment)
            .font(.system(size: layout.textSize, weight: .medium).monospacedDigit())
    }

    private var labelWidth: CGFloat {
        PlayerTransportTimeRow.labelWidth(duration: max(duration ?? 0, clock.seconds), scale: layout.scale)
    }

    static func labelWidth(duration: Double, scale: CGFloat) -> CGFloat {
        let digits: CGFloat = duration >= 36000 ? 62 : duration >= 3600 ? 54 : duration >= 600 ? 42 : 35
        return digits * scale
    }

    private func hover(_ x: CGFloat?) {
        guard let x, let duration, duration > 0 else {
            isHovered = false
            preview.place = nil
            return
        }
        isHovered = true
        let start = layout.horizontalPadding + layout.timeInset + labelWidth + Spacing.md * layout.scale
        let track = layout.width - start * 2
        guard track > 0 else { return }
        preview.place = .init(seconds: duration * Double(x / track), x: start + x)
    }

    private func drag(_ fraction: Double, _ phase: PlayerTransportTrackInput.Phase) {
        let seconds = fraction * (duration ?? 0)
        switch phase {
        case .moved:
            holdDrag(true)
            held = seconds
            if duration != nil { actions.scrub(seconds) }
        case .ended:
            held = nil
            if duration != nil { actions.endScrub(seconds) }
            holdDrag(false)
        }
    }

    private func step(_ seconds: Double) -> KeyPress.Result {
        guard duration != nil else { return .ignored }
        actions.skip(seconds)
        return .handled
    }
}

/// The picture under the pointer with the line said then on it, above the
/// bar. The time is at the bottom, so it stays still. A file that gives no
/// pictures shows the line alone.
private struct PlayerTransportPreviewLayer: View {
    let preview: PlayerTransportPreview
    let layout: PlayerTransportLayout
    let actions: PlayerTransportActions
    let shown: (Bool) -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        PlayerTransportPreviewPlacement(x: preview.place?.x ?? 0, maximumWidth: layout.previewMaximumWidth) {
            if let place = preview.place {
                if let frames = actions.frames, !frames.isUnavailable {
                    picture(place, frames)
                } else {
                    words(place)
                }
            }
        }
        .frame(width: layout.width, height: layout.height + layout.previewGap, alignment: .bottom)
        .onChange(of: preview.place != nil) { _, isShown in shown(isShown) }
        .onChange(of: preview.place?.seconds) { _, seconds in
            if let seconds { actions.frames?.show(seconds) } else { actions.frames?.hide() }
        }
        .onDisappear { actions.frames?.hide() }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func picture(_ place: PlayerTransportPreview.Place, _ frames: PlayerPreviewFrames) -> some View {
        let size = layout.previewPicture(for: actions.pictureSize)
        let edge = Spacing.xs * layout.scale
        return VStack(spacing: Spacing.xxs * layout.scale) {
            ZStack(alignment: .bottom) {
                Color.black
                if let image = frames.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                }
                // A narrow picture has no room for words that can be read.
                if !actions.pictureHasLine, size.width >= 120 * layout.scale { line(place, width: size.width) }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: Radius.panel * layout.scale - edge, style: .continuous))
            time(place).padding(.bottom, Spacing.xxs * layout.scale)
        }
        .padding(edge)
        .foregroundStyle(.white)
        .modifier(PlayerTransportSurface(cornerRadius: Radius.panel * layout.scale))
    }

    /// Only the language that is read: a second one is too small here.
    @ViewBuilder
    private func line(_ place: PlayerTransportPreview.Place, width: CGFloat) -> some View {
        if let line = actions.lineText(place.seconds)?.split(separator: "\n").first {
            Text(line)
                .font(.system(size: layout.textSize, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Spacing.sm * layout.scale)
                .padding(.top, Spacing.lg * layout.scale)
                .padding(.bottom, Spacing.xs * layout.scale)
                .frame(width: width)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .init(x: 0.5, y: 0.6)))
        }
    }

    private func time(_ place: PlayerTransportPreview.Place) -> some View {
        Text(Transcript.timeLabel(place.seconds))
            .font(.system(size: layout.textSize, weight: .semibold).monospacedDigit())
    }

    private func words(_ place: PlayerTransportPreview.Place) -> some View {
        // The language that is read, then the original under it, a step lower.
        let lines = (actions.lineText(place.seconds) ?? "").split(separator: "\n").prefix(2)
        return VStack(spacing: Spacing.xxs * layout.scale) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(line)
                    .font(.system(size: index == 0 ? layout.lineTextSize : layout.textSize, weight: index == 0 ? .medium : .regular))
                    .foregroundStyle(.white.opacity(index == 0 || contrast == .increased ? 1 : 0.8))
                    .lineLimit(3)
            }
            time(place).padding(.top, lines.isEmpty ? 0 : Spacing.xxs * layout.scale)
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding(.horizontal, Spacing.lg * layout.scale)
        .padding(.vertical, Spacing.sm * layout.scale)
        .modifier(PlayerTransportSurface(cornerRadius: Radius.panel * layout.scale))
    }
}

/// Puts the card's bottom at the top of the given frame, over `x`.
private struct PlayerTransportPreviewPlacement: SwiftUI.Layout {
    let x: CGFloat
    let maximumWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for card in subviews {
            let size = card.sizeThatFits(.init(width: maximumWidth, height: nil))
            let centre = PlayerTransportPreviewPosition.centre(pointer: x, preview: size.width, bar: bounds.width)
            card.place(at: CGPoint(x: bounds.minX + centre, y: bounds.minY), anchor: .bottom, proposal: .init(size))
        }
    }
}

// MARK: - Volume

private struct PlayerTransportVolume: View {
    let volume: Double
    let layout: PlayerTransportLayout
    let isFocused: Bool
    let setVolume: (Double) -> Void
    let holdDrag: (Bool) -> Void
    @State private var held: Double?
    @State private var isHovered = false
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        PlayerTransportTrack(
            fraction: held ?? volume, isActive: isHovered || held != nil || isFocused, scale: layout.scale
        )
        .overlay {
            PlayerTransportTrackInput(hover: { isHovered = $0 != nil }) { fraction, phase in
                held = phase == .moved ? fraction : nil
                setVolume(fraction)
                holdDrag(phase == .moved)
            }
        }
        .frame(width: layout.volumeWidth, height: layout.buttonSize)
        .contentShape(.focusEffect, .capsule)
        .focusable(interactions: .activate)
        .onKeyPress(keys: [.leftArrow, .downArrow]) { _ in step(-0.1) }
        .onKeyPress(keys: [.rightArrow, .upArrow]) { _ in step(0.1) }
        .help(localizer.t(L.Playback.volume))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(localizer.t(L.Playback.volume))
        .accessibilityValue(volume.formatted(.percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: _ = step(0.1)
            case .decrement: _ = step(-0.1)
            @unknown default: break
            }
        }
    }

    private func step(_ change: Double) -> KeyPress.Result {
        setVolume(min(max(volume + change, 0), 1))
        return .handled
    }
}
