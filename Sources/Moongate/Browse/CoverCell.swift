import AppKit
import MoongateCore
import SwiftUI

/// A cover with its title and one line of status. Content, so no glass.
/// `controls` are the buttons a card shows under the pointer (Home); the
/// grid has none. They sit on the cover's bottom edge, above its line.
struct CoverCell<Controls: View>: View {
    let card: ItemCard
    let isSelected: Bool
    /// False while another pane has the keyboard, as in Finder.
    let isEmphasized: Bool
    /// False on Home, as on Apple TV: a finished video is its picture and
    /// title, and only a state worth knowing (failed, cancelled, running)
    /// gets a line under them. The grid keeps where and when it came from.
    var showsDoneStatus = true
    /// True on Home's 继续观看 only, as on Apple TV: where it was left, at
    /// the foot of the picture. Everywhere else the picture and the title
    /// are enough, and the video's page has the rest.
    var showsProgress = false
    /// While searching: the line that was found, in place of where the video
    /// came from. A click on it plays from there; the cover still resumes.
    var match: SubtitleSearchMatch? = nil
    var openMatch: (SubtitleSearchMatch) -> Void = { _ in }
    /// Where that line sits in the cell, so the grid lets clicks through to it.
    var matchFrameChanged: (CGRect) -> Void = { _ in }
    @ViewBuilder let controls: Controls

    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            cover
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(card.title)
                    // 13 pt medium; two lines kept for every title, so the
                    // status lines of a row stay level (12-16).
                    .font(.body.weight(.medium))
                    .lineLimit(2, reservesSpace: true)
                    // A link differs at its end, not its start.
                    .truncationMode(card.link == nil ? .tail : .middle)
                    .multilineTextAlignment(.leading)
                statusLine
            }
            .padding(.horizontal, Spacing.xxs)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .help(card.linkHelp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(card.title)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var cover: some View {
        Color.clear
            .overlay {
                // The hairline follows the cover's corners instead of a square
                // edge that the clip cuts open at each corner.
                VideoThumbnail(
                    url: card.coverURL, cornerRadius: Radius.cover, placeholderFont: .largeTitle,
                    videoFileURL: card.videoFileURL, showsProgressWhileLoading: false
                )
            }
            .overlay(alignment: .bottom) {
                CoverBottomEdge(strip: strip, timeLeft: timeLeft) { controls }
            }
            .overlay(alignment: .topTrailing) { topEdge }
            .aspectRatio(16 / 9, contentMode: .fit)
            .modifier(CoverFrame(
                ring: isEmphasized ? Color.accentColor : Color(nsColor: .unemphasizedSelectedContentBackgroundColor),
                showsRing: isSelected
            ))
    }

    /// The pin, then how far a running task has got, at the cover's top
    /// right: apart from the watched line at its foot, so the two never look
    /// alike (12-17).
    private var topEdge: some View {
        HStack(spacing: Spacing.sm) {
            if card.isPinned {
                Image(systemName: "pin.fill")
                    .font(.caption)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 2)
            }
            if let activity = card.activity {
                CoverActivityRing(activity: activity)
            }
        }
        .padding(Spacing.md)
    }

    @ViewBuilder
    private var statusLine: some View {
        if let match {
            SubtitleMatchButton(match: match) { openMatch(match) }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { matchFrameChanged($0) }
        } else if showsDoneStatus || !card.status.isComplete {
            statusLabel
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        let label = LibraryStatusLabel(status: card.status, text: card.statusText(in: .cover))
            .font(.subheadline)
            .monospacedDigit()
        // Most videos are finished; a symbol before each of them is noise.
        if card.status.isComplete {
            label.labelStyle(.titleOnly)
        } else {
            label.labelStyle(.titleAndIcon)
        }
    }

    private var accessibilityValue: String {
        BrowseAccessibility.coverValue(card, localizer: localizer)
    }

    private var strip: CoverStrip { showsProgress ? CoverStrip(card) : .none }

    /// Beside the watched line, as on Apple TV and the iPhone: how much is left.
    private var timeLeft: String? {
        guard case .watched = strip, let watched = card.watched else { return nil }
        return HomeShelves.timeLeft(watched, localizer: localizer)
    }
}

extension CoverCell where Controls == EmptyView {
    static var minimumWidth: CGFloat { 208 }
    /// The cover is 16:9; below it is room for two lines of title (13 pt)
    /// and one of status (11 pt), with a little to spare.
    static func height(forWidth width: CGFloat) -> CGFloat { (width * 9 / 16).rounded() + 66 }

    init(
        card: ItemCard, isSelected: Bool, isEmphasized: Bool, match: SubtitleSearchMatch? = nil,
        openMatch: @escaping (SubtitleSearchMatch) -> Void = { _ in },
        matchFrameChanged: @escaping (CGRect) -> Void = { _ in }
    ) {
        self.init(
            card: card, isSelected: isSelected, isEmphasized: isEmphasized, match: match,
            openMatch: openMatch, matchFrameChanged: matchFrameChanged
        ) { EmptyView() }
    }
}

/// The subtitle line a search found, after its time. One line, the height of
/// the status it stands in for, so a row of covers stays level.
struct SubtitleMatchButton: View {
    let match: SubtitleSearchMatch
    let action: () -> Void
    @EnvironmentObject private var localizer: Localizer
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.sm) {
                Text(match.formattedTime)
                    .monospacedDigit()
                    .fixedSize()
                    .foregroundStyle(Color.accentColor)
                Text(match.text.split(whereSeparator: \.isNewline).joined(separator: " "))
                    .truncationMode(.tail)
                    .underline(isHovered)
                    .foregroundStyle(isHovered ? .primary : .secondary)
            }
            .font(.subheadline)
            .lineLimit(1)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(match.accessibilityLabel(localizer: localizer))
        .accessibilityLabel(match.accessibilityLabel(localizer: localizer))
    }
}

/// What runs along the bottom of a cover at rest: how far the video was
/// watched, or nothing. A running task is the ring at the top instead
/// (`CoverActivityRing`), and hides the line while it runs.
enum CoverStrip: Equatable {
    case none
    case watched(Double)

    init(_ card: ItemCard) {
        if card.activity == nil, card.showsWatchedProgress, let fraction = card.watched?.fraction {
            self = .watched(fraction)
        } else {
            self = .none
        }
    }

    /// From the strip's bottom to the cover's: the corner inset.
    var bottomInset: CGFloat { Spacing.md }
}

/// How far a running task has got, as a small ring on dark glass at a
/// cover's top right, the way the iPhone shows it: white on a faint track,
/// spinning while the amount is unknown, a pause symbol when paused.
struct CoverActivityRing: View {
    let activity: ItemCard.Activity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static let diameter: CGFloat = 24

    var body: some View {
        ZStack {
            if let progress = activity.shownProgress {
                Circle().stroke(.white.opacity(0.3), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: max(0.03, min(progress, 1)))
                    .stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else if !activity.isPaused {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Circle().stroke(.white.opacity(0.3), lineWidth: 2)
            }
            if activity.isPaused {
                Image(systemName: "pause.fill")
                    .font(.system(size: 6, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 14, height: 14)
        .frame(width: Self.diameter, height: Self.diameter)
        .background {
            if reduceTransparency { Circle().fill(Color(white: 0.15)) }
        }
        .glassEffect(reduceTransparency ? .identity : .regular.tint(.black.opacity(0.3)), in: .circle)
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: activity.shownProgress)
        .accessibilityHidden(true)
    }
}

/// The bottom edge of a cover: the hover buttons stacked above its strip, so
/// they never sit on the watched line, in one layout for every card.
struct CoverBottomEdge<Controls: View>: View {
    let strip: CoverStrip
    /// Written at the line's end, in the cover's white.
    var timeLeft: String? = nil
    @ViewBuilder let controls: Controls

    init(strip: CoverStrip, timeLeft: String? = nil, @ViewBuilder controls: () -> Controls) {
        self.strip = strip
        self.timeLeft = timeLeft
        self.controls = controls()
    }

    init(card: ItemCard, @ViewBuilder controls: () -> Controls) {
        self.init(strip: CoverStrip(card), controls: controls)
    }

    var body: some View {
        VStack(spacing: Spacing.sm) {
            controls
                .padding(.horizontal, Spacing.md)
                .environment(\.colorScheme, .dark)
            stripView
        }
        .padding(.bottom, strip.bottomInset)
    }

    @ViewBuilder
    private var stripView: some View {
        switch strip {
        case .none:
            EmptyView()
        case .watched(let fraction):
            // The strip is progress, not an action. The hover row owns Play.
            HStack(spacing: Spacing.sm) {
                WatchedProgressLine(fraction: fraction)
                if let timeLeft {
                    Text(timeLeft)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .shadow(color: .black.opacity(0.6), radius: 2)
                }
            }
            // Keep the remaining time centred on the line without raising it.
            .frame(height: WatchedProgressLine.height)
            .padding(.horizontal, Spacing.md)
            .accessibilityHidden(true)
        }
    }
}

extension ItemCard {
    enum StatusPlace {
        /// The line under a cover in the grid.
        case cover
        /// The list's status column, which has its own Site and Added columns.
        case listColumn
    }

    /// The one status line of a video. Only a finished video says where and when
    /// it came from (in the grid; the list has columns for that); every other video
    /// says where it stands. A running task gives its step and the time left. What
    /// a finished video still has to say (`note`) is in the inspector, not here.
    func statusText(in place: StatusPlace) -> String {
        if status.isComplete {
            guard place == .cover else { return "" }
            let date = addedAt.formatted(date: .abbreviated, time: .omitted)
            return site.isEmpty ? date : "\(site) · \(date)"
        }
        if let activity, !activity.compactDetail.isEmpty { return activity.compactDetail }
        return status.text
    }
}

/// Rounds a cover and draws the selection ring around it. The ring's outline
/// is the container and the cover takes its corners from it, so the two stay
/// concentric from one number.
struct CoverFrame: ViewModifier {
    let ring: Color
    let showsRing: Bool

    /// The ring's outer corner.
    static let ringRadius: CGFloat = Radius.coverRing
    /// From the cover's edge to the ring's outer edge.
    static let ringGap: CGFloat = Spacing.xs
    static let ringWidth: CGFloat = Stroke.selection
    /// What the cover's corner comes to; also its floor (`Radius.cover`).
    static var coverRadius: CGFloat { ringRadius - ringGap }

    func body(content: Content) -> some View {
        content
            .clipShape(.rect(corners: .concentric(minimum: .fixed(Self.coverRadius)), isUniform: true))
            .overlay {
                // A concentric shape cannot stroke its inside, so the line is
                // centred half its width in from the ring's outer edge.
                ConcentricRectangle(
                    corners: .concentric(minimum: .fixed(Self.ringRadius - Self.ringWidth / 2)), isUniform: true
                )
                .stroke(ring, lineWidth: Self.ringWidth)
                .padding(Self.ringWidth / 2 - Self.ringGap)
                .opacity(showsRing ? 1 : 0)
            }
            // The container is the cover grown by the gap; the padding is
            // taken back so the layout is the cover's alone.
            .padding(Self.ringGap)
            .containerShape(.rect(cornerRadius: Self.ringRadius, style: .continuous))
            .padding(-Self.ringGap)
    }
}

/// A 3 pt line of how much was watched, white on a faint white track, as the
/// TV app draws it. No accent colour: it is content, not a control.
struct WatchedProgressLine: View {
    let fraction: Double

    static let height: CGFloat = 3

    var body: some View {
        Capsule()
            .fill(.white.opacity(0.3))
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(.white)
                        .frame(width: max(Self.height, proxy.size.width * min(max(fraction, 0), 1)))
                }
            }
            .frame(height: Self.height)
            .shadow(color: .black.opacity(0.35), radius: 1)
    }
}
