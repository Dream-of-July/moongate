import SwiftUI

/// The player's one control bar. Placeholder look; the visual design replaces
/// this file and keeps this initializer.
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

    var body: some View {
        HStack {
            Button("Play", systemImage: state.isPlaying ? "pause.fill" : "play.fill", action: actions.togglePlayback)
            Slider(
                value: Binding(get: { clock.seconds }, set: { actions.scrub($0) }),
                in: 0 ... max(state.duration ?? 1, 0.1)
            ) { editing in
                hold(.drag, editing)
                if !editing { actions.endScrub(clock.seconds) }
            }
            .disabled(state.duration == nil)
            subtitleControl()
            Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right", action: actions.toggleFullScreen)
        }
        .labelStyle(.iconOnly)
        .padding()
        .frame(maxWidth: min(availableWidth - 32, 860))
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .onHover { hold(.hover, $0) }
    }
}
