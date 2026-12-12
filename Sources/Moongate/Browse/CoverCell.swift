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
    private static let cornerRadius: CGFloat = 12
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
            .overlay(alignment: .topTrailing) { pin }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(.rect(cornerRadius: Self.cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Self.cornerRadius + 4, style: .continuous)
                    .strokeBorder(
                        isEmphasized ? Color.accentColor : Color(nsColor: .unemphasizedSelectedContentBackgroundColor),
                        lineWidth: 3
                    )
                    .padding(-4)
                    .opacity(isSelected ? 1 : 0)
            }
    }

    @ViewBuilder
    private var progress: some View {
        if let activity = card.activity {
            ProgressView(value: activity.progress)
                .progressViewStyle(.linear)
                .tint(activity.isPaused ? Color.secondary : Color.accentColor)
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.sm)
                // Increase Contrast: a darker strip so the bar stands out on any cover.
                .background(.black.opacity(contrast == .increased ? 0.75 : 0.45))
                .environment(\.colorScheme, .dark)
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
        let date = card.addedAt.formatted(date: .abbreviated, time: .omitted)
        return card.site.isEmpty ? date : "\(card.site) · \(date)"
    }

    private var accessibilityValue: String {
        BrowseAccessibility.coverValue(card, localizer: localizer)
    }
}
