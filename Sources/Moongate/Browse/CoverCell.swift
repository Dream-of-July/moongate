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
            .overlay(alignment: .bottom) { CoverBottomEdge(card: card) { controls } }
            .overlay(alignment: .topTrailing) { pin }
            .aspectRatio(16 / 9, contentMode: .fit)
            .modifier(CoverFrame(
                ring: isEmphasized ? Color.accentColor : Color(nsColor: .unemphasizedSelectedContentBackgroundColor),
                showsRing: isSelected
            ))
    }

    @ViewBuilder
    private var pin: some View {
        if card.isPinned {
            Image(systemName: "pin.fill")
                .font(.caption)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 2)
                .padding(Spacing.md)
        }
    }

    @ViewBuilder
    private var statusLine: some View {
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
}

extension CoverCell where Controls == EmptyView {
    static var minimumWidth: CGFloat { 208 }
    /// The cover is 16:9; below it is room for two lines of title (13 pt)
    /// and one of status (11 pt), with a little to spare.
    static func height(forWidth width: CGFloat) -> CGFloat { (width * 9 / 16).rounded() + 66 }

    init(card: ItemCard, isSelected: Bool, isEmphasized: Bool) {
        self.init(card: card, isSelected: isSelected, isEmphasized: isEmphasized) { EmptyView() }
    }
}

/// What runs along the bottom of a cover at rest: a task's bar, else how far
/// the video was watched, else nothing.
enum CoverStrip: Equatable {
    case none
    case watched(Double)
    case task(ItemCard.Activity)

    init(_ card: ItemCard) {
        if let activity = card.activity {
            self = .task(activity)
        } else if card.showsWatchedProgress, let fraction = card.watched?.fraction {
            self = .watched(fraction)
        } else {
            self = .none
        }
    }

    /// From the strip's bottom to the cover's: a task's bar runs to the edge,
    /// a watched line and the buttons alone keep the corner inset.
    var bottomInset: CGFloat {
        if case .task = self { return 0 }
        return Spacing.md
    }
}

/// The bottom edge of a cover: the hover buttons stacked above its strip, so
/// they never sit on the line or the bar, in one layout for every card.
struct CoverBottomEdge<Controls: View>: View {
    let strip: CoverStrip
    @ViewBuilder let controls: Controls
    @Environment(\.colorSchemeContrast) private var contrast

    init(strip: CoverStrip, @ViewBuilder controls: () -> Controls) {
        self.strip = strip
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
            // How far the video was watched: a thin white line; a task's bar
            // takes its place while a task runs.
            WatchedProgressLine(fraction: fraction)
                .padding(.horizontal, Spacing.md)
                .accessibilityHidden(true)
        case .task(let activity):
            ProgressView(value: activity.shownProgress)
                .progressViewStyle(.linear)
                .tint(activity.isPaused ? Color.secondary : Color.accentColor)
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.sm)
                // Increase Contrast: a darker strip so the bar stands out on any cover.
                .background(.black.opacity(contrast == .increased ? 0.75 : 0.45))
                .environment(\.colorScheme, .dark)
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
