import MoongateMobileCore
import SwiftUI

/// Sizes of the buttons on a large picture (the home page's and a video's
/// page) and on a card, so a "…" is never smaller than the button beside it.
enum HeroButtonMetrics {
    /// The height of a `.controlSize(.extraLarge)` capsule, which the other
    /// main buttons on the picture still use; a test measures it.
    static let capsuleHeight: CGFloat = 36
    /// The capsule's own side padding at that size.
    static let capsulePadding: CGFloat = 18
    /// The round buttons that show on a card under the pointer.
    static let cardButtonDiameter: CGFloat = 24

    /// Watched this little or less still shows a sliver of white.
    static let minimumFill: CGFloat = 9

    /// How much of the capsule, from the left, is solid white. A video not
    /// started (or finished, which shows no progress) is all white.
    static func fillWidth(total: CGFloat, fraction: Double?, minimum: CGFloat = minimumFill) -> CGFloat {
        guard total > 0 else { return 0 }
        guard let fraction else { return total }
        let clamped = min(max(fraction, 0), 1)
        return min(total, max(minimum, (total * clamped).rounded()))
    }

    /// The watched percentage read aloud: never 0 % or 100 % for a video
    /// that is part way, as "剩 1 分钟" and "已看 100%" would disagree.
    static func watchedPercent(_ fraction: Double) -> Int {
        min(99, max(1, Int((min(max(fraction, 0), 1) * 100).rounded())))
    }

    /// The size of a round button's symbol.
    static func symbolSize(diameter: CGFloat) -> CGFloat {
        max(12, (diameter * 0.4).rounded())
    }
}

/// The picture's Play: one capsule that also shows how much was watched.
/// The watched part, from the left, is solid white with black words; the
/// rest is glass with white words. One mask cuts both, so the words read at
/// any point.
struct ResumeButton: View {
    let title: String
    /// 0…1 for a video part way through; nil for one not started or finished.
    let fraction: Double?
    /// "继续播放，剩 38 分钟，已看 30%" while part way; otherwise the title.
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "play.fill")
        }
        .buttonStyle(ResumeButtonStyle(fraction: fraction))
        .accessibilityLabel(accessibilityLabel)
    }
}

extension ResumeButton {
    /// Play, or Resume with the minutes left while part way; finished
    /// videos show no progress (`showsWatchedProgress`).
    init(card: ItemCard, localizer: Localizer, action: @escaping () -> Void) {
        if card.showsWatchedProgress, let watched = card.watched {
            let minutes = HomeShelves.minutesLeft(watched)
            self.init(
                title: localizer.t(L.Home.resumeMinutesLeft, minutes),
                fraction: watched.fraction,
                accessibilityLabel: localizer.t(
                    L.Home.resumeAccessibility, minutes, HeroButtonMetrics.watchedPercent(watched.fraction)
                ),
                action: action
            )
        } else {
            let play = localizer.t(L.Library.play)
            self.init(title: play, fraction: nil, accessibilityLabel: play, action: action)
        }
    }
}

struct ResumeButtonStyle: ButtonStyle {
    let fraction: Double?

    func makeBody(configuration: Configuration) -> some View {
        ResumeButtonBody(configuration: configuration, fraction: fraction)
    }
}

private struct ResumeButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let fraction: Double?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        label(.white)
            .background {
                GeometryReader { button in
                    ZStack(alignment: .leading) {
                        if fraction != nil { base }
                        Rectangle()
                            .fill(.white)
                            .frame(width: HeroButtonMetrics.fillWidth(total: button.size.width, fraction: fraction))
                    }
                    .clipShape(.capsule)
                }
            }
            .overlay {
                GeometryReader { button in
                    label(.black)
                        .frame(width: button.size.width, height: button.size.height)
                        .mask(alignment: .leading) {
                            Rectangle()
                                .frame(width: HeroButtonMetrics.fillWidth(total: button.size.width, fraction: fraction))
                        }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .contentShape(.capsule)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }

    private func label(_ color: Color) -> some View {
        configuration.label
            .lineLimit(1)
            .foregroundStyle(color)
            .padding(.horizontal, HeroButtonMetrics.capsulePadding)
            .frame(height: HeroButtonMetrics.capsuleHeight)
    }

    /// The part not watched yet: white glass, or a solid dark grey when
    /// glass would not read (Reduce Transparency, Increase Contrast).
    @ViewBuilder
    private var base: some View {
        if reduceTransparency || contrast == .increased {
            Capsule().fill(Color(white: 0.24))
        } else {
            Color.clear.glassEffect(.regular.tint(.white.opacity(0.25)), in: .capsule)
        }
    }
}

/// A round glass button with an explicit size, so a plain button and a
/// "…" menu next to it come out the same.
struct RoundGlassButtonStyle: ButtonStyle {
    let diameter: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .font(.system(size: HeroButtonMetrics.symbolSize(diameter: diameter), weight: .medium))
            .frame(width: diameter, height: diameter)
            .contentShape(.circle)
            .glassEffect(.regular.interactive(), in: .circle)
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// One round icon button; its title is its tooltip and what VoiceOver reads.
struct RoundGlassButton: View {
    let title: String
    let systemImage: String
    let diameter: CGFloat
    let action: () -> Void

    var body: some View {
        Button(title, systemImage: systemImage, action: action)
            .buttonStyle(RoundGlassButtonStyle(diameter: diameter))
            .help(title)
    }
}

/// The round "…" with a video's menu, as big as the button beside it.
struct MoreMenuButton<Content: View>: View {
    let title: String
    let diameter: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu(content: content) {
            Label(title, systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .menuStyle(.button)
        .buttonStyle(RoundGlassButtonStyle(diameter: diameter))
        .fixedSize()
        .help(title)
    }
}

/// Whether a card's hover buttons show. Opening the "…" menu moves the
/// pointer's tracking to the menu, which reports the pointer as gone; if the
/// buttons went away then, the menu would go with them. So they stay while a
/// menu opened over the card is open. A submenu (Export, Share) may report
/// its own begin and end, so the hold counts them and lasts until the
/// outermost one ends.
struct HomeCardHover: Equatable {
    private(set) var isPointerInside = false
    private var openMenus = 0

    var holdsForMenu: Bool { openMenus > 0 }
    var showsButtons: Bool { isPointerInside || holdsForMenu }

    mutating func pointer(inside: Bool) {
        isPointerInside = inside
    }

    /// Any menu began tracking: only one opened while over this card, or a
    /// submenu of it, holds the card.
    mutating func menuBegan() {
        if isPointerInside || holdsForMenu { openMenus += 1 }
    }

    mutating func menuEnded() {
        if openMenus > 0 { openMenus -= 1 }
    }
}
