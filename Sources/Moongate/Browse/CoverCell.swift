import AppKit
import MoongateCore
import SwiftUI

/// A cover with its title and one line of status. Content, so no glass.
struct CoverCell: View {
    let card: ItemCard
    let isSelected: Bool
    /// False while another pane has the keyboard, as in Finder.
    let isEmphasized: Bool

    static let minimumWidth: CGFloat = 208
    /// The cover is 16:9; below it is room for two lines of title and one of
    /// status.
    static func height(forWidth width: CGFloat) -> CGFloat { (width * 9 / 16).rounded() + 66 }
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            cover
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(card.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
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
            .overlay(alignment: .bottom) { progress }
            .overlay(alignment: .bottom) { watched }
            .overlay(alignment: .topTrailing) { pin }
            .aspectRatio(16 / 9, contentMode: .fit)
            .modifier(CoverFrame(
                ring: isEmphasized ? Color.accentColor : Color(nsColor: .unemphasizedSelectedContentBackgroundColor),
                showsRing: isSelected
            ))
    }

    @ViewBuilder
    private var progress: some View {
        if let activity = card.activity {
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

    /// How far the video was watched: a thin white line, apart from a task's
    /// bar, which takes its place while a task runs.
    @ViewBuilder
    private var watched: some View {
        if card.showsWatchedProgress, let fraction = card.watched?.fraction {
            WatchedProgressLine(fraction: fraction)
                .padding(.horizontal, Spacing.md)
                .padding(.bottom, Spacing.md)
                .accessibilityHidden(true)
        }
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
            .font(.caption)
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
