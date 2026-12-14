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
                    .multilineTextAlignment(.leading)
                statusLine
            }
            .padding(.horizontal, Spacing.xxs)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(card.title)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var cover: some View {
        Color.clear
            .overlay {
                VideoThumbnail(
                    url: card.coverURL, cornerRadius: 0, placeholderFont: .largeTitle,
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

    private var statusLine: some View {
        LibraryStatusLabel(status: card.status, text: statusText)
            .font(.caption)
            .monospacedDigit()
            .labelStyle(.titleAndIcon)
    }

    /// A finished video says where and when it came from; anything else says
    /// where it stands.
    private var statusText: String {
        if let activity = card.activity, !activity.detail.isEmpty { return activity.detail }
        guard card.activity == nil, card.failure == nil, card.status.tone == .normal else {
            return card.status.text
        }
        if let note = card.note { return note }
        let date = card.addedAt.formatted(date: .abbreviated, time: .omitted)
        return card.site.isEmpty ? date : "\(card.site) · \(date)"
    }

    private var accessibilityValue: String {
        BrowseAccessibility.coverValue(card, localizer: localizer)
    }
}

/// Rounds a cover and draws the selection ring around it. The ring's outline
/// is the container and the cover takes its corners from it, so the two stay
/// concentric from one number.
struct CoverFrame: ViewModifier {
    let ring: Color
    let showsRing: Bool

    /// The ring's outer corner.
    static let ringRadius: CGFloat = 16
    /// From the cover's edge to the ring's outer edge.
    static let ringGap: CGFloat = 4
    static let ringWidth: CGFloat = 3
    /// What the cover's corner comes to; also its floor.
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
