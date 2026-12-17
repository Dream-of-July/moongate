import MoongateMobileCore
import SwiftUI

/// Sizes of the buttons on a large picture (the home page's and a video's
/// page) and on a card, so a "…" is never smaller than the button beside it.
enum HeroButtonMetrics {
    /// The main buttons on a large picture and the round ones beside them:
    /// 40 pt (12-16 plan), taller than any system control size; a test
    /// measures it.
    static let capsuleHeight: CGFloat = 40
    /// A capsule is never narrower, so a short title such as "播放" still
    /// makes a button and not a pill.
    static let capsuleMinimumWidth: CGFloat = 160
    /// The capsule's own side padding.
    static let capsulePadding: CGFloat = 20
    /// Watched this little or less still shows a whole rounded end: a cut
    /// through the curve looks like a second, smaller capsule.
    static let minimumFill: CGFloat = capsuleHeight / 2

    /// How much of the capsule, from the leading edge, is white: all of it
    /// for Play (nil).
    static func fillWidth(total: CGFloat, fraction: Double?) -> CGFloat {
        guard total > 0 else { return 0 }
        guard let fraction else { return total }
        let clamped = min(max(fraction, 0), 1)
        return min(total, max(minimumFill, (total * clamped).rounded()))
    }
    /// The round buttons that show on a card under the pointer.
    static let cardButtonDiameter: CGFloat = 24
    /// The capsules' words: 15 pt semibold.
    static let labelFont: Font = .title3.weight(.semibold)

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

/// The picture's Play: a solid white capsule with black words, as Apple
/// TV's is (12-17). How far along it is shows on the picture's info line
/// and on the 继续观看 cards, not in the button.
struct ResumeButton: View {
    let title: String
    /// 0…1 while part way: that share of the capsule, from the leading
    /// edge, is white and the rest Liquid Glass. nil: all white.
    var fraction: Double? = nil
    /// "继续播放，剩 38 分钟，已看 30%" while part way; otherwise the title.
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "play.fill")
        }
        .buttonStyle(HeroCapsuleButtonStyle(fraction: fraction))
        .accessibilityLabel(accessibilityLabel)
    }
}

extension ResumeButton {
    /// Play, or Resume while part way; VoiceOver also reads the minutes
    /// left and the percent watched. Finished videos show no progress
    /// (`showsWatchedProgress`).
    init(card: ItemCard, localizer: Localizer, action: @escaping () -> Void) {
        if card.showsWatchedProgress, let watched = card.watched {
            let minutes = HomeShelves.minutesLeft(watched)
            self.init(
                title: localizer.t(L.Home.resume),
                fraction: watched.fraction,
                accessibilityLabel: localizer.t(
                    L.Home.resumeAccessibility, minutes, HeroButtonMetrics.watchedPercent(watched.fraction)
                ),
                action: action
            )
        } else {
            let play = localizer.t(L.Library.play)
            self.init(title: play, accessibilityLabel: play, action: action)
        }
    }
}

/// The white capsule on a large picture: Play, or a video page's fix in
/// Play's place.
struct HeroCapsuleButtonStyle: ButtonStyle {
    var fraction: Double? = nil

    func makeBody(configuration: Configuration) -> some View {
        HeroCapsuleBody(configuration: configuration, fraction: fraction)
    }
}

private struct HeroCapsuleBody: View {
    let configuration: ButtonStyleConfiguration
    let fraction: Double?
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        // Three layers: the part not watched yet at the bottom (glass), the
        // words in white, then the white with black words over them, cut by
        // one capsule. The white is laid on the glass, not drawn in it: in
        // it the glass's edge bent the white into a pill of its own.
        label(.white)
            .background {
                if fraction != nil { base }
            }
            .overlay {
                GeometryReader { button in
                    let fill = HeroButtonMetrics.fillWidth(total: button.size.width, fraction: fraction)
                    ZStack(alignment: .leading) {
                        Rectangle()
                            // Under the pointer the white gives a little, as glass lights up.
                            .fill(.white.opacity(isHovered && isEnabled ? 0.9 : 1))
                            .frame(width: fill)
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
            .opacity(configuration.isPressed ? 0.8 : isEnabled ? 1 : 0.5)
            .onHover { isHovered = $0 }
    }

    private func label(_ color: Color) -> some View {
        configuration.label
            .font(HeroButtonMetrics.labelFont)
            .lineLimit(1)
            .foregroundStyle(color)
            .padding(.horizontal, HeroButtonMetrics.capsulePadding)
            .frame(minWidth: HeroButtonMetrics.capsuleMinimumWidth)
            .frame(height: HeroButtonMetrics.capsuleHeight)
    }

    /// The part not watched yet: white glass, or a solid dark grey when
    /// glass would not read (Reduce Transparency, Increase Contrast).
    @ViewBuilder
    private var base: some View {
        if reduceTransparency || contrast == .increased {
            Capsule().fill(Color(white: 0.24))
        } else {
            Color.clear.glassEffect(.regular.tint(.white.opacity(0.12)).interactive(), in: .capsule)
        }
    }
}

/// A choice of the same size as the white capsule: glass, white words. The
/// two answers to a video's subtitle question.
struct HeroGlassCapsuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(HeroButtonMetrics.labelFont)
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, HeroButtonMetrics.capsulePadding)
            .frame(minWidth: HeroButtonMetrics.capsuleMinimumWidth)
            .frame(height: HeroButtonMetrics.capsuleHeight)
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
            .opacity(configuration.isPressed ? 0.75 : 1)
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
