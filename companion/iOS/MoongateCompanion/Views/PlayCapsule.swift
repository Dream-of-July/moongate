import MoongateRemoteCore
import SwiftUI

/// Sizes every screen shares, so a "…" is never smaller than the button
/// beside it: neighbours share one size and differ only by style, and every
/// target is at least 44 pt.
enum ControlMetrics {
    /// The height of a main capsule and the diameter of the round buttons
    /// beside it.
    static let height: CGFloat = 44
    /// A capsule's side padding.
    static let capsulePadding: CGFloat = 22
    /// Above and below the words: 17 pt text plus this stays within 44 pt,
    /// so only large text makes a capsule taller.
    static let capsuleVerticalPadding: CGFloat = 10
    /// The narrowest a play capsule gets, so a short word still makes a
    /// button and not a pill.
    static let capsuleMinimumWidth: CGFloat = 148
    /// The size of a round button's symbol.
    static let symbolSize: CGFloat = 17
    /// Watched this little or less still shows the fill: the whole rounded
    /// end. A cut through the curve looked like a second, smaller capsule.
    static let minimumFill: CGFloat = height / 2

    /// How much of the capsule, from the leading edge, is white. A video not
    /// started (or finished, which shows no progress) is all white.
    static func fillWidth(total: CGFloat, fraction: Double?) -> CGFloat {
        guard total > 0 else { return 0 }
        guard let fraction else { return total }
        let clamped = min(max(fraction, 0), 1)
        return min(total, max(minimumFill, (total * clamped).rounded()))
    }

    /// The watched percentage read aloud: never 0 % or 100 % for a video
    /// part way, as "剩 1 分钟" and "已看 100%" would disagree.
    static func watchedPercent(_ fraction: Double) -> Int {
        min(99, max(1, Int((min(max(fraction, 0), 1) * 100).rounded())))
    }
}

extension AppModel {
    /// How much was watched, 0…1, when playback would pick up part way; nil
    /// when it starts from the beginning (not started, or finished). Uses
    /// the same rule as the player, so the fill never promises a resume that
    /// then starts over.
    func watchedFraction(for item: RemoteItem) -> Double? {
        guard let from = resumePoint(for: item), let duration = item.duration, duration > 0 else { return nil }
        return from / duration
    }
}

/// The one primary button of a screen: a capsule that plays. Part way
/// through, the watched share from the leading edge is solid white with
/// black words and the rest Liquid Glass with white words; one mask cuts
/// both, so the words read at any point. The words
/// stay short ("播放" or "继续播放") and VoiceOver reads the time left as
/// the value. Same look as the Mac's `ResumeButton`.
struct PlayCapsule: View {
    let title: String
    /// 0…1 for a video part way through; nil for one not started or finished.
    var fraction: Double? = nil
    /// Shows a spinner in place of the play symbol while the player opens.
    let isStarting: Bool
    /// "剩 38 分钟，已看 30%" while part way; empty otherwise.
    let accessibilityValue: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isStarting {
                    ProgressView()
                } else {
                    Image(systemName: "play.fill")
                }
                Text(title)
            }
            .font(.headline)
        }
        .buttonStyle(PlayCapsuleStyle(fraction: fraction))
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityValue)
    }
}

extension PlayCapsule {
    /// Play, or Resume when it picks up part way; the minutes left go to
    /// VoiceOver.
    init(item: RemoteItem, model: AppModel, isStarting: Bool, action: @escaping () -> Void) {
        let fraction = model.watchedFraction(for: item)
        var value = ""
        if let fraction, let left = model.remainingWords(for: item) {
            value = "\(left)，已看 \(ControlMetrics.watchedPercent(fraction))%"
        }
        self.init(
            title: fraction == nil ? "播放" : "继续播放",
            fraction: fraction,
            isStarting: isStarting,
            accessibilityValue: value,
            action: action
        )
    }
}

struct PlayCapsuleStyle: ButtonStyle {
    var fraction: Double? = nil

    func makeBody(configuration: Configuration) -> some View {
        PlayCapsuleBody(configuration: configuration, fraction: fraction)
    }
}

private struct PlayCapsuleBody: View {
    let configuration: ButtonStyleConfiguration
    let fraction: Double?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    /// Glass would not read (Reduce Transparency, Increase Contrast): the
    /// part not watched yet is a solid dark grey instead.
    private var solid: Bool { reduceTransparency || contrast == .increased }

    var body: some View {
        // Three layers: the part not watched yet at the bottom (Liquid
        // Glass), the words in white, then the white with black words over
        // them, cut by one capsule. The white is laid on the glass, not
        // drawn in it: in it the glass's edge bent the white into a pill of
        // its own. A video not started is all white.
        label(.white)
            .background {
                if fraction != nil {
                    if solid {
                        Capsule().fill(Color(white: 0.24))
                    } else {
                        // Lightly tinted, so the picture behind shows through
                        // and the edge catches the light, as the "…" beside it.
                        Color.clear.glassEffect(.regular.tint(.white.opacity(0.12)), in: .capsule)
                    }
                }
            }
            .overlay {
                GeometryReader { button in
                    let fill = ControlMetrics.fillWidth(total: button.size.width, fraction: fraction)
                    ZStack(alignment: .leading) {
                        Rectangle().fill(.white).frame(width: fill)
                        label(.black)
                            .frame(width: button.size.width, height: button.size.height)
                            .mask(alignment: .leading) { Rectangle().frame(width: fill) }
                    }
                    .frame(width: button.size.width, height: button.size.height, alignment: .leading)
                    .clipShape(.capsule)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .contentShape(.capsule)
            // The glass and the white give together, so they never part.
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.45)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }

    private func label(_ color: Color) -> some View {
        configuration.label
            .lineLimit(1)
            .foregroundStyle(color)
            .tint(color)
            .padding(.horizontal, ControlMetrics.capsulePadding)
            // Room above and below the words once large text makes the
            // capsule grow past 44 pt; at the usual sizes it stays 44.
            .padding(.vertical, ControlMetrics.capsuleVerticalPadding)
            .frame(minWidth: ControlMetrics.capsuleMinimumWidth, minHeight: ControlMetrics.height)
    }
}

/// The round glass shape with a fixed size, for a button or a `Menu`'s
/// label alike, so a plain button and a "…" next to it come out the same.
/// Over a playing video pass `.clear`.
struct GlassCircle<Content: View>: View {
    var diameter: CGFloat = ControlMetrics.height
    var glass: Glass = .regular
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        content
            .labelStyle(.iconOnly)
            .font(.system(size: ControlMetrics.symbolSize, weight: .semibold))
            .frame(width: diameter, height: diameter)
            .contentShape(.circle)
            .background {
                if reduceTransparency { Circle().fill(Color(white: 0.2)) }
            }
            .glassEffect(reduceTransparency ? .identity : glass.interactive(), in: .circle)
    }
}

/// A round glass button at the shared size.
struct GlassCircleStyle: ButtonStyle {
    var diameter: CGFloat = ControlMetrics.height
    var glass: Glass = .regular

    func makeBody(configuration: Configuration) -> some View {
        GlassCircle(diameter: diameter, glass: glass) { configuration.label }
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
